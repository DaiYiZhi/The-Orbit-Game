// Initial guesses use two-body arcs. All endpoint residuals come from public
// SDK Rail worlds. The application makes the separate authoritative review.
#include "mission.hpp"
#include "relative.hpp"
#include <tuple>
#include <algorithm>
#include <cmath>
#include <map>
#include <limits>
#include <queue>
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
    Branch branch{};
};
struct Route {
    double departure{}, cost{};
    Vec3 initial{};
    std::vector<Leg> legs;
};
using RouteKey=std::vector<std::tuple<std::string,std::size_t,bool,bool,Root>>;
RouteKey signature(const Route& route) {
    RouteKey ids;
    for (const auto& leg:route.legs) ids.emplace_back(leg.id,leg.branch.revolutions,leg.branch.prograde,
                                                    leg.branch.long_way,leg.branch.root);
    return ids;
}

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
    double horizon{}, allowance{}, minimum=std::numeric_limits<double>::infinity();
    double earliest=std::numeric_limits<double>::infinity();
    std::size_t affordable{};
    // Each correction iteration starts at the same undisturbed state.
    double probe_epoch{};
    Row probe_initial{};
    std::size_t settled{};
    double probe_mass{};
    explicit Search(const Request& r,const std::function<void()>& timer)
        : req(r), budget(timer), spec(r.environment) {
        check(spec.mode==orbit::Mode::Rail && !spec.rail_sha256.empty(),"Expected a pinned Rail");
        check(r.now>=0 && r.departure>r.now && r.flight>=600. && std::isfinite(r.flight) && r.coverage>r.departure &&
              std::isfinite(r.coverage) && r.altitude>r.craft.radius_m && std::isfinite(r.altitude) &&
              r.origin!=r.target && r.via.size()<=6 && (!r.auto_via || r.via.empty()) &&
              r.exhaust>0. && std::isfinite(r.exhaust) && r.thrust>0. && std::isfinite(r.thrust) &&
              r.dry>0. && r.craft.inertial_mass_kg>r.dry &&
              r.craft.gravity_mass_kg==0.,"Invalid transfer request");
        check(std::isfinite(r.min_flight) && std::isfinite(r.max_flight) && std::isfinite(r.wait) &&
              r.min_flight>=0. && r.max_flight>=r.min_flight && (r.wait>=0. || r.wait==-1.) &&
              (!r.max_flight || r.min_flight>=600.) &&
              (r.correction_fraction==0. || (r.correction_fraction>=.1 && r.correction_fraction<=.95)),
              "Invalid transfer window");
        check(std::isfinite(r.max_dv) && (r.max_dv>=0. || r.max_dv==-1.) && std::isfinite(r.reserve) &&
              r.reserve>=0. && r.dry+r.reserve<r.craft.inertial_mass_kg,"Invalid fuel reserve");
        allowance=r.exhaust*std::log(r.craft.inertial_mass_kg/(r.dry+r.reserve));
        if (r.max_dv>=0.) allowance=std::min(allowance,r.max_dv);
        probe_epoch=r.now;
        probe_initial=row(r.craft.position_m,r.craft.velocity_m_s);
        probe_mass=r.craft.inertial_mass_kg;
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
        check(bodies.at(ids.at(r.target)).radius_m>0.,"Target has no surface");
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

    // A partial path only influences the next leg through its incoming
    // excess velocity. Retain the best prefixes per arrival branch instead
    // of constructing a Cartesian product over all flybys and revolutions.
    std::vector<Route> score(const std::vector<std::string>& path, const Row& parking, double departure,
                             double duration,double shift) const {
        std::vector<Route> previous;
        double now=departure;
        auto state=center==req.origin ? parking : at(req.origin,departure);
        auto settings=req.search.arcs;
        settings.minimum_radius_m=bodies.at(ids.at(center)).radius_m+
            std::max(req.search.min_altitude_m,req.craft.radius_m);
        for (std::size_t i=0;i<path.size();++i) {
            const auto& id=path[i];
            const double fraction=(i+1.)/path.size();
            const double t=departure+duration*(fraction+shift*fraction*(1.-fraction));
            const auto target=at(id,t);
            auto arcs=solve_lambert(pos(state),pos(target),cross(pos(state),vel(state)),t-now,mu(center),settings,budget);
            std::vector<Route> next;
            for (const auto& arc:arcs) {
                budget();
                const auto delta=sub(arc.leave,vel(state));
                const Leg leg{id,t,sub(arc.arrive,vel(target)),{},arc.branch};
                if (!i) {
                    Route route;
                    route.departure=departure;
                    try {
                        route.initial=center==req.origin ? delta :
                            sub(escape(pos(parking),delta,mu(req.origin)),vel(parking));
                        if (center!=req.origin) {
                            const auto v=add(vel(parking),route.initial);
                            const auto r=pos(parking);
                            const double floor=bodies.at(ids.at(req.origin)).radius_m+req.craft.radius_m;
                            if (dot(r,v)<0. && periapsis(r,v,mu(req.origin))<=floor) continue;
                        }
                    } catch (const std::invalid_argument&) { continue; }
                    route.cost=length(route.initial);
                    route.legs.push_back(leg);
                    next.push_back(std::move(route));
                    continue;
                }
                std::vector<std::pair<double,std::size_t>> costs;
                for (std::size_t p=0;p<previous.size();++p) {
                    if ((p&255)==0) budget();
                    const auto& last=previous[p].legs.back();
                    const auto vin=length(last.incoming),vout=length(delta);
                    if (std::min(vin,vout)<1.e-12) continue;
                    const auto turn=std::acos(std::clamp(dot(unit(last.incoming),unit(delta)),-1.,1.));
                    const auto allowed=2.*std::asin(1./(1.+radius(last.id)*vin*vin/mu(last.id)));
                    costs.emplace_back(previous[p].cost+std::hypot(vout-vin,2.*vin*std::sin(std::abs(turn-allowed)/2.)),p);
                }
                const auto keep=std::min(costs.size(),req.search.results);
                std::partial_sort(costs.begin(),costs.begin()+keep,costs.end());
                for (std::size_t p=0;p<keep;++p) {
                    auto route=previous[costs[p].second];
                    route.legs.back().outgoing=delta;
                    route.cost=costs[p].first;
                    route.legs.push_back(leg);
                    next.push_back(std::move(route));
                }
            }
            if (next.empty()) return {};
            previous=std::move(next);
            state=target;
            now=t;
        }
        if (req.capture) {
            const double vc=std::sqrt(mu(req.target)/radius(req.target));
            for (auto& route:previous)
                route.cost+=std::hypot(length(route.legs.back().incoming),std::sqrt(2.)*vc)-vc;
        }
        return previous;
    }

    std::vector<Route> candidates() {
        const auto paths_to_try=paths();
        auto pilot=req.craft;
        pilot.inertia_kg_m2.reset();
        pilot.mass_stages.clear();
        pilot.angular_velocity_rad_s={};
        orbit::World parking(spec,{pilot});
        const auto current=parking.state().rows;
        const auto local=relative(current.back(),current.at(ids.at(req.origin)));
        const double axis=1./(2./length(pos(local))-dot(vel(local),vel(local))/mu(req.origin));
        check(axis>0. && std::isfinite(axis),"Expected a bound parking orbit");
        const double period=2.*pi*std::sqrt(axis*axis*axis/mu(req.origin));
        const double wait=req.optimize ? (req.wait<0. ? period : req.wait) : 0.;
        const double first=req.departure+(req.finite ? std::min({600.,.1*period,wait}) : 0.);
        const bool range=req.optimize && req.max_flight>0.;
        const double low=range ? req.min_flight : std::max(600.,req.flight*(req.optimize ? .84 : 1.));
        const double high=range ? req.max_flight : req.flight*(req.optimize?1.16:1.);
        const double latest=std::min(horizon-low,req.departure+wait);
        check(first<=latest && low>=600.,"No transfer windows within coverage");
        const bool multi=paths_to_try.size()>1;
        // A launch date changes planetary phase. Within each date, scan a
        // parking revolution too. Integrate the parking trajectory only once.
        const double span=latest-first;
        const auto density=req.search.density;
        check(density>0 && density<=9007199254740991ULL/128 && req.search.results>0,"Invalid search density");
        const auto dates=span<=period ? std::size_t(0) : static_cast<std::size_t>(
            std::ceil(std::min((multi?16.:48.)*density,span/period)));
        const std::size_t phases=span==0. ? 0 : density*(dates ? (multi?8:24) : 64);
        const std::size_t bins=density*(range ? (multi?14:48) : (req.optimize?4:0));
        auto better=[&](const Route& a,const Route& b){
            const double at=a.legs.back().at,bt=b.legs.back().at;
            if (req.earliest && at!=bt) return at<bt;
            return a.cost!=b.cost ? a.cost<b.cost : at<bt;
        };
        // Keep a bounded list per route, so a dense grid cannot evict all
        // dates of a different flyby sequence before numerical correction.
        using Heap=std::priority_queue<Route,std::vector<Route>,decltype(better)>;
        std::map<RouteKey,Heap> heaps;
        const double width=std::min(period,dates ? span/(dates+1.) : span);
        for (std::size_t date=0;date<=dates;++date) {
            const double start=first+(dates?(span-width)*double(date)/dates:0.);
            for (std::size_t phase=0;phase<=phases;++phase) {
                budget();
                const double departure=std::min(latest,start+(phases?width*phase/phases:0.));
                if (departure<parking.time_s() || (date && !phase && departure-parking.time_s()<1.e-7)) continue;
                while (parking.time_s()<departure) {
                    budget();
                    const auto next=std::min(departure,parking.time_s()+4.*day);
                    check(parking.advance_to(next).time_s==next,"Transfer outside Rail coverage");
                }
                const auto states=parking.state().rows;
                const auto parked=relative(states.back(),states.at(ids.at(req.origin)));
                const double upper=std::min(high,horizon-departure);
                if (upper<low) continue;
                std::set<double> durations;
                if (range) {
                    for (std::size_t i=0;i<=bins;++i) { if ((i&255)==0) budget(); durations.insert(low+(upper-low)*i/bins); }
                    // Also sample short times in a window spanning years.
                    if (upper>4.*low)
                        for (std::size_t i=1;i<bins/2;++i) {
                            if ((i&255)==0) budget();
                            durations.insert(low*std::pow(upper/low,2.*i/bins));
                        }
                    if (req.flight>=low && req.flight<=upper) durations.insert(req.flight);
                } else {
                    for (std::size_t i=0;i<=bins;++i) {
                        if ((i&255)==0) budget();
                        durations.insert(req.flight*(bins ? .84+.32*i/bins : 1.));
                    }
                }
                for (size_t index=0;index<paths_to_try.size();++index) {
                    const auto& path=paths_to_try[index];
                    const int spread=req.optimize && path.size()>1 ? 2 : 0;
                    for (int shift=-spread;shift<=spread;++shift) {
                        for (double duration:durations) {
                            if (duration<600. || departure+duration>horizon) continue;
                            budget();
                            try {
                                auto routes=score(path,parked,departure,duration,shift*.32);
                                for (auto& route:routes) {
                                    ++examined;
                                    if (!std::isfinite(route.cost)) continue;
                                    minimum=std::min(minimum,route.cost);
                                    if (route.cost>allowance) continue;
                                    earliest=std::min(earliest,route.legs.back().at);
                                    ++affordable;
                                    auto& heap=heaps.try_emplace(signature(route),better).first->second;
                                    const auto keep=std::max<std::size_t>(128*density,req.search.results);
                                    if (req.search.continuous || heap.size()<keep || better(route,heap.top())) {
                                        heap.push(std::move(route));
                                        if (!req.search.continuous && heap.size()>keep) heap.pop();
                                    }
                                }
                                if (req.progress) req.progress(examined,0);
                            } catch (const std::invalid_argument&) {}
                        }
                    }
                }
            }
        }
        std::vector<Route> options;
        for (auto& [key,heap]:heaps) while (!heap.empty()) {
            if ((options.size()&255)==0) budget();
            options.push_back(heap.top());
            heap.pop();
        }
        if (options.empty() && std::isfinite(minimum))
            throw std::invalid_argument("Transfer budget: "+std::to_string(std::llround(minimum))+
                    " / "+std::to_string(std::llround(allowance)));
        std::stable_sort(options.begin(),options.end(),better);
        check(!options.empty(),"No Lambert branches");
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
        const double start=brake ? at-dt : std::max(req.departure,at-center*dt);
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
            b.position_m=pos(probe_initial);
            b.velocity_m_s=vel(probe_initial);
            b.inertial_mass_kg=probe_mass;
            b.epoch_s=probe_epoch;
            ships.push_back(b);
            double mass=b.inertial_mass_kg;
            for (std::size_t k=settled;k<commands.size();++k) {
                const auto& command=commands[k];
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
        auto policy=spec;
        policy.initial_time_s=probe_epoch;
        orbit::World world(policy,std::move(ships));
        world.schedule_many(inputs);
        while (world.time_s()<t) {
            budget();
            const auto stop=std::min(t,world.time_s()+policy.window_s);
            check(stop>world.time_s() && world.advance_to(stop).time_s==stop,"Transfer outside Rail coverage");
        }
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

    Solution shoot(const Route& route,const DepartureState& state_at) {
        Solution result;
        result.center=center;
        result.candidates=examined;
        result.minimum_estimate=minimum;
        result.earliest_estimate=earliest;
        result.affordable=affordable;
        result.available_dv=allowance;
        double mass=req.craft.inertial_mass_kg;
        double leave=route.departure;
        probe_epoch=req.now;
        probe_initial=row(req.craft.position_m,req.craft.velocity_m_s);
        probe_mass=mass;
        settled=0;
        if (state_at && leave-req.now>day) {
            // Do not integrate months of parking orbits on every Jacobian
            // evaluation. Preserve room for the entire finite injection.
            const double lead=req.finite ? mass*req.exhaust/req.thrust+1. : 0.;
            const double epoch=std::max(req.now,leave-lead);
            probe_initial=state_at(epoch,{},route.legs.back().at);
            probe_epoch=epoch;
        }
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
                const auto reference=at(route.legs[i-1].id,route.legs[i-1].at);
                auto policy=req.search.arcs;
                policy.min_revs=0;
                policy.max_revs=leg.branch.revolutions;
                policy.retrograde=!leg.branch.prograde;
                policy.prograde=leg.branch.prograde;
                policy.minimum_radius_m=bodies.at(ids.at(center)).radius_m+
                    std::max(req.search.min_altitude_m,req.craft.radius_m);
                // The post-flyby coast may have consumed part of a turn.
                const auto arcs=solve_lambert(pos(state),pos(target),cross(pos(reference),vel(reference)),
                                              leg.at-leave,mu(center),policy,budget);
                check(!arcs.empty(),"No post-flyby Lambert branch");
                const auto nearest=std::min_element(arcs.begin(),arcs.end(),[&](const Arc& a,const Arc& b){
                    const auto rank=[&](const Arc& arc){
                        return std::make_tuple(length(sub(sub(arc.arrive,vel(target)),leg.incoming)),
                            arc.branch.root!=leg.branch.root);
                    };
                    return rank(a)<rank(b);
                });
                x=row(sub(nearest->leave,vel(state)));
            }
            double span=leg.at-leave;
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
            if (state_at && route.legs.size()==1 && req.correction_fraction>0. && span>10.*day) {
                // First target the incoming asymptote. Re-anchor the final
                // correction on the actual coast from the original snapshot.
                const double lead=std::min(.04*span,10.*day);
                const auto goal=approach.upstream(lead);
                refine(leg,leg.at-lead,span,x,3,std::max(1000.,lead),make,
                       [&](Row s){return row(sub(pos(s),goal));});
                auto injection=action(leave,pos(x),mass);
                result.commands.push_back(injection);
                leave+=span*req.correction_fraction;
                const auto epoch=leave-(req.finite ? mass*req.exhaust/req.thrust+1. : 0.);
                check(epoch>injection.time_s+injection.duration_s,"Overlapping midcourse correction");
                probe_initial=state_at(epoch,result.commands,leg.at);
                probe_epoch=epoch;
                probe_mass=mass;
                settled=result.commands.size();
                span=leg.at-leave;
                // A nonzero seed also works with powered actions, whose
                // direction and mass curve are undefined for a zero vector.
                x=row(mul(unit(leg.incoming),.01));
            }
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
            if (!i && !settled && req.wait>=0.)
                check(departure.time_s<=req.departure+req.wait,"Departure outside requested window");
            check(departure.time_s>=req.departure &&
                  (!i || departure.time_s>=route.legs[i-1].at+.1*(leg.at-route.legs[i-1].at)) &&
                  departure.time_s+departure.duration_s<leg.at,"Burn overlaps the encounter");
            result.commands.push_back(departure);
            if (terminal && req.capture) {
                auto arrival=action(leg.at,vel(x),mass,true);
                check(arrival.time_s>=departure.time_s+departure.duration_s,"Overlapping arrival");
                result.commands.push_back(arrival);
            }
            result.visits.push_back({leg.id,leg.at,r,std::min(span*.04,7200.),leg.branch});
        }
        const double dv=req.exhaust*std::log(req.craft.inertial_mass_kg/mass);
        check(dv<=allowance+1.e-7 && mass>=req.dry+req.reserve-1.e-7,"Corrected route exceeds budget");
        return result;
    }
};
} // namespace

Solution solve(const Request& request,const std::function<void()>& budget,
               const DepartureState& state_at,const Review& review) {
    if (request.torch) return solve_torch(request,budget,review);
    Search search(request,budget);
    const auto options=search.candidates();
    std::size_t accepted=0,tries=0;
    std::optional<Solution> first;
    std::string reason,review_error;
    // Keep distinct flyby paths in the short list before retrying nearby
    // dates of the cheapest path.
    std::set<RouteKey> tried;
    std::set<std::size_t> done;
    for (int pass=0;pass<2;++pass) {
        for (std::size_t i=0;i<options.size();++i) {
            const auto& route=options[i];
            if (pass==0 && !tried.insert(signature(route)).second) continue;
            if (!done.insert(i).second) continue;
            budget();
            ++tries;
            if (request.progress) request.progress(search.examined,tries);
            Solution candidate;
            try { candidate=search.shoot(route,state_at); }
            catch (const std::invalid_argument& e) { reason=e.what(); continue; }
            if (review) {
                try { review(candidate); }
                catch (const std::invalid_argument& e) { review_error=e.what(); continue; }
            }
            if (!first) first=candidate;
            if (++accepted>=request.search.results && !request.search.continuous) return *first;
        }
    }
    if (first) return *first;
    if (!review_error.empty()) throw std::invalid_argument(review_error);
    throw std::invalid_argument("No converged trajectory in the search budget: "+reason);
}
} // namespace orbit_planner
