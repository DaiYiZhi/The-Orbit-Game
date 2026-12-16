#include "mission.hpp"

#include <algorithm>
#include <cmath>
#include <limits>
#include <map>
#include <stdexcept>
#include <utility>

namespace orbit_planner {
namespace {
constexpr double day=86400.;
constexpr double G=6.67430e-11;
void require(bool ok,const char* message) {
    if (!ok) throw std::invalid_argument(message);
}
Vec3 add(Vec3 x,Vec3 y) { return {x[0]+y[0],x[1]+y[1],x[2]+y[2]}; }
Vec3 sub(Vec3 x,Vec3 y) { return {x[0]-y[0],x[1]-y[1],x[2]-y[2]}; }
Vec3 scale(Vec3 x,double k) { return {k*x[0],k*x[1],k*x[2]}; }
double dot(Vec3 x,Vec3 y) { return x[0]*y[0]+x[1]*y[1]+x[2]*y[2]; }
Vec3 cross(Vec3 x,Vec3 y) {
    return {x[1]*y[2]-x[2]*y[1],x[2]*y[0]-x[0]*y[2],x[0]*y[1]-x[1]*y[0]};
}
double norm(Vec3 x) { return std::hypot(x[0],x[1],x[2]); }
Vec3 unit(Vec3 x) {
    const double size=norm(x);
    require(size>1.e-12 && std::isfinite(size),"Torch direction is singular");
    return scale(x,1./size);
}
Vec3 position(const Row& x) { return {x[0],x[1],x[2]}; }
Vec3 velocity(const Row& x) { return {x[3],x[4],x[5]}; }
Row combine(Vec3 x,Vec3 y) { return {x[0],x[1],x[2],y[0],y[1],y[2]}; }
struct Flight {
    Solution plan;
    double end{},mass{},peak{};
};

// The six unknowns are the two *integrated* thrust delta-v vectors.
// For a timed trajectory these determine thrust. At fixed thrust or
// acceleration they determine the flip epoch and the final epoch instead.
struct Torch {
    const Request& r;
    const std::function<void()>& budget;
    orbit::WorldSpec spec;
    std::unique_ptr<orbit::World> ephemeris;
    std::size_t origin{},target{};
    bool timed;
    double horizon{},radius{},mu{},allowance{},start{};
    Vec3 radial{},tangent{};
    std::size_t evaluations{};

    Torch(const Request& request,const std::function<void()>& timer)
        : r(request),budget(timer),spec(r.environment),
          timed(r.thrust_n==0. && r.acceleration_m_s2==0.) {
        require(spec.mode==orbit::Mode::Rail && !spec.rail_sha256.empty() && r.origin!=r.target &&
                !r.auto_via && r.via.empty() && !r.finite && r.correction_fraction==0.,
                "Torch requires direct flight");
        for (double v:{r.now,r.departure,r.flight,r.burn_duration_s,r.brake_duration_s,r.reserve,
                       r.thrust_n,r.acceleration_m_s2,r.altitude,r.coverage})
            require(std::isfinite(v) && v>=0.,"Invalid torch profile");
        require(r.departure>r.now && r.flight>=600. && r.altitude>r.craft.radius_m &&
                r.dry>0. && r.exhaust>0. && r.thrust>0. && r.craft.gravity_mass_kg==0. &&
                std::isfinite(r.max_dv) && (r.max_dv>=0. || r.max_dv==-1.),"Invalid torch profile");
        require(r.craft.inertial_mass_kg>r.dry+r.reserve,"Invalid fuel reserve");
        if (timed) {
            require(r.burn_duration_s>0. && r.brake_duration_s>0. &&
                    r.burn_duration_s+r.brake_duration_s<=r.flight+1.e-7,"Invalid torch durations");
        } else {
            require((r.thrust_n>0.)!=(r.acceleration_m_s2>0.) &&
                    r.burn_duration_s==0. && r.brake_duration_s==0.,"Invalid torch profile");
            require(std::max(r.thrust_n,r.acceleration_m_s2*r.craft.inertial_mass_kg)<=r.thrust,
                    "Torch exceeds rated thrust");
        }
        allowance=r.exhaust*std::log(r.craft.inertial_mass_kg/(r.dry+r.reserve));
        if (r.max_dv>=0.) allowance=std::min(allowance,r.max_dv);
        require(allowance>0.,"Torch exceeds budget");
        spec.contacts=false;
        spec.initial_time_s=r.now;
        spec.window_s=r.coverage+1.;
        ephemeris=std::make_unique<orbit::World>(spec);
        const auto bodies=ephemeris->specification();
        auto index=[&](const std::string& id){
            const auto it=std::find_if(bodies.begin(),bodies.end(),[&](const auto& b){return b.id==id;});
            require(it!=bodies.end() && it->radius_m>0. && it->gravity_mass_kg>0.,"Missing transfer ephemeris");
            return static_cast<std::size_t>(it-bodies.begin());
        };
        origin=index(r.origin);
        target=index(r.target);
        mu=G*bodies[target].gravity_mass_kg;
        radius=bodies[target].radius_m+r.altitude;
        horizon=ephemeris->advance_to(r.coverage).time_s;
        require(horizon>r.departure && (!timed || r.departure+r.flight<=horizon),"Torch outside coverage");
        spec.window_s=21600.;
    }

    Row at(std::size_t id,double t) const {
        return ephemeris->sample({t}).front().at(id);
    }

    // Keep throttle and mass continuous between subsegments. For acceleration
    // mode, T0=a*m0, T1=a*m1 and trapezoidal integration of dm/dt=-T/ve
    // give m1=m0*(1-k/2)/(1+k/2). Split at k<=.04, using the actual times
    // and the same linear throttle law as the committed propulsion ledger.
    void leg(Flight& f,Vec3 dv,double duration) const {
        const auto dir=unit(dv);
        const double delta=norm(dv);
        const double loss=f.mass*(-std::expm1(-delta/r.exhaust));
        if (!timed) duration=r.thrust_n>0. ? loss*r.exhaust/r.thrust_n : delta/r.acceleration_m_s2;
        const double begin=f.end;
        require(duration>0. && begin+duration>begin && std::isfinite(duration),"Invalid torch durations");
        const double k=r.acceleration_m_s2*duration/r.exhaust;
        require(k<=2.4,"Torch acceleration range");
        const int segments=std::max(1,static_cast<int>(std::ceil(k/.04)));
        const double fixed=timed ? loss*r.exhaust/duration : r.thrust_n;
        for (int i=1;i<=segments;++i) {
            const double next=i==segments ? begin+duration : begin+duration*i/segments;
            const double dt=next-f.end;
            const double half=.5*r.acceleration_m_s2*dt/r.exhaust;
            const double t0=half>0. ? f.mass*r.acceleration_m_s2 : fixed;
            const double t1=t0*(1.-half)/(1.+half);
            require(dt>0. && t1>0. && std::isfinite(t0),"Invalid torch durations");
            const auto thrust=scale(dir,t0);
            const auto initial=norm(thrust);
            const double slope=(t1-initial)/dt;
            f.plan.commands.push_back({f.end,dt,thrust,t1});
            f.mass+=dt*(-initial/r.exhaust-dt*.5*slope/r.exhaust);
            require(f.mass>0.,"Torch exceeds budget");
            f.peak=std::max(f.peak,t0);
            f.end=next;
        }
    }

    Flight profile(Row dv) const {
        Flight f;
        f.mass=r.craft.inertial_mass_kg;
        f.end=start;
        leg(f,position(dv),r.burn_duration_s);
        f.plan.boost_end_s=f.end;
        if (timed) f.end=std::max(f.end,start+r.flight-r.brake_duration_s);
        f.plan.brake_start_s=f.end;
        leg(f,velocity(dv),timed ? (start+r.flight)-f.end : 0.);
        require(f.end<=horizon,"Torch outside coverage");
        return f;
    }

    // Two finite arcs have different acceleration centroids as fuel burns.
    // A straight-line boundary-value solution seeds the full IAS15 solve.
    double centroid(double delta) const {
        if (r.acceleration_m_s2>0.) return .5;
        const double x=delta/r.exhaust;
        return x<.001 ? .5+x/12. : 1./(-std::expm1(-x))-1./x;
    }
    Row desired(double time) const {
        const auto body=at(target,time);
        const double speed=std::sqrt((r.capture?1.:2.)*mu/radius);
        return combine(add(position(body),scale(radial,radius)),add(velocity(body),scale(tangent,speed)));
    }
    Row seed(const Row& pilot) {
        double t=timed?r.flight:std::min(r.flight,horizon-start);
        const double a=r.thrust_n>0. ? r.thrust_n/r.craft.inertial_mass_kg : r.acceleration_m_s2;
        if (!timed) {
            const double distance=norm(sub(position(at(target,start)),position(pilot)));
            t=std::min(t,2.*std::sqrt(distance/a));
        }
        require(t>0. && start+t<=horizon,"Torch outside coverage");
        const auto line=unit(sub(position(at(target,start+t)),position(pilot)));
        radial=scale(line,-1.);
        tangent=unit(cross(std::abs(line[2])<.95 ? Vec3{0.,0.,1.} : Vec3{1.,0.,0.},line));
        double t1=timed?r.burn_duration_s:t*.5,t2=timed?r.brake_duration_s:t*.5;
        Vec3 first{},second{};
        for (int iter=0;iter<20;++iter) {
            const auto goal=desired(start+t);
            const auto drift=sub(sub(position(goal),position(pilot)),scale(velocity(pilot),t));
            const auto dv=sub(velocity(goal),velocity(pilot));
            const double c1=centroid(norm(first))*t1,c2=t-(1.-centroid(norm(second)))*t2;
            require(c2>c1,"Invalid torch durations");
            first=scale(sub(drift,scale(dv,t-c2)),1./(c2-c1));
            second=sub(dv,first);
            if (timed) continue;
            const auto f=profile(combine(first,second));
            const double next=f.end-start;
            require(next>=1.,"Invalid torch durations");
            const double split=(f.plan.boost_end_s-start)/next;
            t=std::sqrt(t*next);
            t1=t*split;
            t2=t-t1;
        }
        return combine(first,second);
    }

    // Integrate the nominal and six perturbed spacecraft in a single world.
    // Every spacecraft is a test particle. Evaluate each at its own terminal
    // epoch, including the time derivative of the moving destination.
    std::vector<Row> residuals(const std::vector<Flight>& flights) {
        budget();
        std::vector<orbit::BodySpec> ships;
        std::vector<orbit::Input> inputs;
        std::map<double,std::vector<std::size_t>> arrivals;
        for (std::size_t i=0;i<flights.size();++i) {
            auto ship=r.craft;
            ship.id="_torch_"+std::to_string(i);
            ship.mass_stages.clear();
            ship.inertia_kg_m2.reset();
            ship.angular_velocity_rad_s={};
            ship.shape_center_m={};
            ship.epoch_s=r.now;
            ships.push_back(ship);
            double mass=ship.inertial_mass_kg;
            for (const auto& a:flights[i].plan.commands) {
                const double t0=norm(a.vector),t1=a.end_thrust_n,dt=a.duration_s;
                const double slope=(t1-t0)/dt;
                orbit::Force force;
                force.body_id=ship.id;
                force.start_s=a.time_s;
                force.duration_s=dt;
                for (int j=0;j<3;++j) {
                    force.vector[j]=a.vector[j]/t0*t0;
                    force.rate[j]=a.vector[j]/t0*slope;
                }
                force.mass_kg=orbit::Polynomial{mass,-t0/r.exhaust,-.5*slope/r.exhaust};
                mass+=dt*(-t0/r.exhaust-dt*.5*slope/r.exhaust);
                inputs.emplace_back(force);
            }
            arrivals[flights[i].end].push_back(i);
        }
        orbit::World world(spec,std::move(ships));
        world.schedule_many(inputs);
        std::vector<Row> values(flights.size());
        const auto fixed=ephemeris->specification().size();
        for (const auto& [t,indices]:arrivals) {
            budget();
            while (world.time_s()<t) {
                budget();
                const auto until=std::min(t,world.time_s()+day*14.);
                require(world.advance_to(until).time_s==until,"Torch outside coverage");
            }
            const auto state=world.state();
            const auto goal=desired(t);
            for (auto i:indices) {
                const auto& ship=state.rows.at(fixed+i);
                values[i]=combine(sub(position(ship),position(goal)),sub(velocity(ship),velocity(goal)));
            }
        }
        evaluations+=flights.size();
        budget();
        return values;
    }

    Solution refine(Row x) {
        Row previous{};
        double best=std::numeric_limits<double>::infinity();
        for (int iter=0;iter<16;++iter) {
            std::vector<Flight> probes{profile(x)};
            Row step{};
            for (int j=0;j<6;++j) {
                auto y=x;
                step[j]=std::max(1.e-6,norm(j<3?position(x):velocity(x))*
                                      (best>1.e6 ? 2.e-7 : 2.e-10));
                y[j]+=step[j];
                probes.push_back(profile(y));
            }
            const auto samples=residuals(probes);
            const auto& miss=samples.front();
            const double distance=norm(position(miss)),speed=norm(velocity(miss));
            const auto& f=probes.front();
            const double weight=std::min(20000.,(f.end-start)*.01);
            const double cost=std::hypot(distance,weight*speed);
            if (distance<30. && speed<.03) {
                const double dv=r.exhaust*std::log(r.craft.inertial_mass_kg/f.mass);
                require(f.peak<=r.thrust*(1.+1.e-13),"Torch exceeds rated thrust");
                require(f.mass>=r.dry+r.reserve && dv<=allowance+1.e-6,"Torch exceeds budget");
                require(f.end-start<=r.flight+1.e-6,"Torch outside coverage");
                auto result=f.plan;
                result.candidates=evaluations;
                result.affordable=1;
                result.minimum_estimate=dv;
                result.available_dv=allowance;
                result.earliest_estimate=f.end;
                result.visits.push_back({r.target,f.end,radius,0.});
                return result;
            }
            if (cost>=best) {
                for (int j=0;j<6;++j) x[j]=(x[j]+previous[j])*.5;
                continue;
            }
            Matrix jac{};
            for (int j=0;j<6;++j)
                for (int k=0;k<6;++k) jac[k][j]=(samples[j+1][k]-miss[k])/step[j];
            const auto change=correction(jac,miss);
            previous=x;
            best=cost;
            for (int j=0;j<6;++j) x[j]-=change[j];
        }
        throw std::invalid_argument("Torch correction did not converge");
    }

    Solution run(const Review& review) {
        auto b=r.craft;
        b.mass_stages.clear();
        b.inertia_kg_m2.reset();
        b.angular_velocity_rad_s={};
        orbit::World parking(spec,{b});
        const auto begin=parking.state();
        const auto local=sub(position(begin.rows.back()),position(begin.rows.at(origin)));
        const double g=G*ephemeris->specification().at(origin).gravity_mass_kg;
        const double period=2.*3.141592653589793*std::sqrt(std::pow(norm(local),3)/g);
        const double window=std::min(r.wait<0.?period:r.wait,std::max(0.,horizon-r.departure-(timed?r.flight:600.)));
        struct Launch {double score,epoch,arrival;Row dv;Vec3 normal,along;};
        std::vector<Launch> launches;
        std::string last="Torch outside coverage";
        const std::size_t count=r.optimize && window>0. ? 32*r.search.density : 0;
        for (std::size_t i=0;i<=count;++i) {
            if (r.progress) r.progress(i+1,0);
            start=r.departure+(count?window*i/count:0.);
            budget();
            while (parking.time_s()<start) {
                budget();
                const auto next=std::min(start,parking.time_s()+4.*day);
                require(next>parking.time_s() && parking.advance_to(next).time_s==next,"Torch outside coverage");
            }
            const auto s=parking.state();
            const auto& craft=s.rows.back();
            try {
                const auto x=seed(craft);
                const auto d=unit(position(x));
                const auto pos=unit(sub(position(craft),position(s.rows.at(origin))));
                const auto vel=unit(sub(velocity(craft),velocity(s.rows.at(origin))));
                // Prefer an outward, prograde departure from a low orbit.
                const auto score=dot(d,vel)+.4*dot(d,pos);
                const auto seed_plan=profile(x);
                require(seed_plan.mass>0.,"Torch exceeds budget");
                launches.push_back({score,start,seed_plan.end,x,radial,tangent});
            } catch (const std::invalid_argument& error) { last=error.what(); }
        }
        if (launches.empty()) throw std::invalid_argument(last);
        std::stable_sort(launches.begin(),launches.end(),[&](const auto& a,const auto& b){
            if (!timed && a.arrival!=b.arrival) return a.arrival<b.arrival;
            return a.score>b.score;
        });
        std::optional<Solution> first;
        std::size_t accepted=0;
        for (std::size_t i=0;i<launches.size();++i) {
            budget();
            if (r.progress) r.progress(count+1,i+1);
            try {
                start=launches[i].epoch;
                radial=launches[i].normal;
                tangent=launches[i].along;
                auto result=refine(launches[i].dv);
                result.candidates=evaluations;
                result.affordable=accepted+1;
                if (review) review(result);
                if (!first) first=result;
                if (++accepted>=r.search.results && !r.search.continuous) break;
            } catch (const std::invalid_argument& error) { last=error.what(); }
        }
        if (first) return *first;
        throw std::invalid_argument(last);
    }
};
} // namespace

Solution solve_torch(const Request& r,const std::function<void()>& budget,const Review& review) {
    return Torch(r,budget).run(review);
}
} // namespace orbit_planner
