#include "plans.hpp"
#include "propulsion.hpp"
#include "mission.hpp"
#include "relative.hpp"

#include <algorithm>
#include <atomic>
#include <mutex>
#include <thread>
#include <chrono>
#include <cmath>
#include <map>
#include <limits>
#include <set>
#include <stdexcept>
#include <tuple>
#include <utility>

#ifdef _WIN32
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#include <bcrypt.h>
#else
#include <cerrno>
#include <sys/random.h>
#endif

namespace orbit_game {
namespace {
using namespace orbit;
using namespace orbit::propulsion;
using Clock = std::chrono::steady_clock;
using Key = std::tuple<std::uint64_t,std::string,std::uint64_t>;
constexpr double G = 6.67430e-11;
constexpr double lead_s = .05;
const Channel channel{"orbit_game","maneuver"};

void require(bool test, const char* message) {
    if (!test) throw std::invalid_argument(message);
}

std::string random_id() {
    std::array<unsigned char,32> bytes{};
#ifdef _WIN32
    if (::BCryptGenRandom(nullptr,bytes.data(),static_cast<ULONG>(bytes.size()),BCRYPT_USE_SYSTEM_PREFERRED_RNG)<0)
        throw std::runtime_error("Plan random source unavailable");
#else
    for (std::size_t offset=0; offset<bytes.size();) {
        const auto count = ::getrandom(bytes.data()+offset,bytes.size()-offset,0);
        if (count<0 && errno==EINTR) continue;
        if (count<=0) throw std::runtime_error("Plan random source unavailable");
        offset += count;
    }
#endif
    constexpr char hex[] = "0123456789abcdef";
    std::string result;
    for (const auto x : bytes) {
        result += hex[x>>4];
        result += hex[x&15];
    }
    return result;
}

Key key(const Handle& h) { return {h.world,h.id,h.generation}; }

void verify(const Host& host, const Handle& h) {
    require(key(host.handle(h.id))==key(h),"Stale or foreign body");
}

std::size_t slot(const State& state, const std::string& id) {
    const auto it = std::find(state.ids.begin(),state.ids.end(),id);
    require(it!=state.ids.end(),"Missing body in preview");
    return static_cast<std::size_t>(it-state.ids.begin());
}

Vec3 sub(Vec3 a, Vec3 b) {
    return {a[0]-b[0],a[1]-b[1],a[2]-b[2]};
}
Vec3 scale(Vec3 a, double factor) {
    return {a[0]*factor,a[1]*factor,a[2]*factor};
}
Vec3 cross(Vec3 a, Vec3 b) {
    return {a[1]*b[2]-a[2]*b[1],a[2]*b[0]-a[0]*b[2],a[0]*b[1]-a[1]*b[0]};
}
double norm(Vec3 a) { return std::hypot(a[0],a[1],a[2]); }
Vec3 unit(Vec3 a) {
    const auto size = norm(a);
    require(std::isfinite(size) && size>1.e-12,"Undefined direction");
    return scale(a,1./size);
}

struct Relative {
    Vec3 position, velocity;
    Relative(const Row& a, const Row& b)
        : position{a[0]-b[0],a[1]-b[1],a[2]-b[2]},
          velocity{a[3]-b[3],a[4]-b[4],a[5]-b[5]} {}
    Vec3 tangent() const { return unit(cross(cross(position,velocity),position)); }
};

// A ledger stores the original initial mass and every accepted piece of the
// history. A revision changes only its right-hand suffix, including when a
// replacement boundary cuts a previous burn or falls exactly on a kick.
struct Ledger {
    std::string id;
    std::uint64_t revision = 0;
    double dry;
    Plan plan;
    std::vector<Node> nodes;
    std::vector<double> cruise_stops;

    Ledger(const Craft& c, double mass)
        : id(random_id()), dry(c.dry_mass_kg), plan(c.body.id,dry,mass-dry) {}

    bool active(double now) const {
        return std::any_of(nodes.begin(),nodes.end(),[&](const auto& n) {
            return n.at_s+n.duration_s>now;
        });
    }

    void revise(const Craft& c, std::vector<Node>& suffix, double boundary, double end) {
        require(suffix.size()<=128,"At most 128 maneuver nodes per proposal");
        cruise_stops.clear();
        std::set<std::string> locked;
        nodes.erase(std::remove_if(nodes.begin(),nodes.end(),[&](const auto& n) {
            return n.at_s>=boundary;
        }),nodes.end());
        for (auto& n : nodes) {
            if (n.at_s+n.duration_s>boundary) {
                if (n.end_thrust_n>=0.) {
                    const double initial=norm(n.vector);
                    n.end_thrust_n=initial+(n.end_thrust_n-initial)*((boundary-n.at_s)/n.duration_s);
                }
                n.duration_s=boundary-n.at_s;
            }
            locked.insert(n.id);
        }
        std::vector<Maneuver> moves;
        for (const auto& n : suffix) {
            const double size = norm(n.vector);
            require(n.at_s>=boundary && n.duration_s>=0. && n.at_s+n.duration_s<=end &&
                    std::isfinite(size),"Maneuver outside forecast interval");
            if (!n.id.empty())
                require(n.id.size()<=96 && n.id.find_first_not_of(
                    "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")==std::string::npos &&
                    locked.insert(n.id).second,"Invalid, duplicate or already executed node ID");
            if (n.duration_s==0.) {
                require(n.frame==Frame::Inertial,"Impulse vectors must use inertial axes");
                moves.emplace_back(Kick{n.at_s,c.isp_s,n.vector});
            } else {
                const double final=n.end_thrust_n>=0. ? n.end_thrust_n : size;
                require(size>0 && size<=c.max_thrust_n*(1.+1.e-14) && final<=c.max_thrust_n*(1.+1.e-14),
                        "Thrust outside craft rating");
                moves.emplace_back(Burn{n.at_s,c.isp_s,n.vector,{{0.,size},{n.duration_s,final}},n.frame,
                                        n.frame==Frame::Inertial || n.frame==Frame::Body ? "" : c.primary});
            }
        }
        std::size_t serial = 0;
        for (auto& n : suffix) {
            if (n.id.empty()) {
                do { n.id="N"+std::to_string(++serial); } while (!locked.insert(n.id).second);
            }
        }
        plan = plan.replace_at(boundary,std::move(moves));
        std::stable_sort(suffix.begin(),suffix.end(),[](const auto& a,const auto& b) {
            return std::tie(a.at_s,a.duration_s)<std::tie(b.at_s,b.duration_s);
        });
        nodes.insert(nodes.end(),suffix.begin(),suffix.end());
        ++revision;
    }
};

struct Trial {
    Clock::time_point started = Clock::now();
    const Host& host;
    const Craft& craft;
    State initial;
    std::vector<BodySpec> bodies;
    std::size_t pilot, primary;
    HostCheckpoint snapshot;
    double limit=std::numeric_limits<double>::infinity();
    double wall_limit_s=20.;
    std::function<void()> poll;
    std::vector<std::size_t> context;
    std::set<double> other_stops;

    Trial(const Host& h, const Craft& c)
        : host(h), craft(c), initial(h.state()), bodies(h.specification()),
          pilot(slot(initial,c.body.id)), primary(c.primary.empty() ? pilot : slot(initial,c.primary)),
          snapshot(h.checkpoint()) {
        verify(host,c.body);
        require(bodies.size()==initial.rows.size() && bodies.at(pilot).id==c.body.id &&
                (craft.primary.empty() || bodies.at(primary).id==craft.primary),"Invalid physical roster");
        const std::set<std::string> watched(c.watched.begin(),c.watched.end());
        for (size_t i=0;i<bodies.size();++i)
            if (i!=pilot && (c.watch_all || i==primary || bodies[i].gravity_mass_kg>0. || watched.count(initial.ids[i])))
                context.push_back(i);
    }

    double now() const { return initial.time_s; }
    double mass() const { return initial.mass_kg.at(pilot); }
    double elapsed() const { return std::chrono::duration<double>(Clock::now()-started).count(); }
    void budget() const {
        if (poll) poll();
        if (!(elapsed()<wall_limit_s)) throw std::runtime_error("Preview time budget exceeded");
    }

    Host branch(double end) const {
        budget();
        require(std::isfinite(end) && end>now() && end<=now()+limit,"Preview horizon outside scene budget");
        return Host::fork_forecast(snapshot);
    }

    void schedule(Host& w, double boundary, const Ledger& next) const {
        w.replace_channel_at(w.handle(craft.body.id),channel,boundary,next.plan.suffix());
    }

    State advance(Host& world, double t) const {
        budget();
        // Bound the uninterrupted work spent in an isolated long flight.
        // The engine window, controls and all event stops remain
        // authoritative. In particular a live controller can have short periods.
        const bool controlled=!world.mods().empty();
        const double slice=controlled ? 1. : (poll || wall_limit_s>20. ? 21600. : 120.);
        while (world.time_s()<t) {
            double next=std::min(t,world.time_s()+slice);
            const auto stop=other_stops.upper_bound(world.time_s());
            if (stop!=other_stops.end()) next=std::min(next,*stop);
            require(next>world.time_s(),"Preview clock resolution exhausted");
            world.advance_to(next);
            require(world.time_s()==next,"Forecast crossed ephemeris coverage");
            budget();
        }
        require(world.time_s()==t,"Forecast crossed ephemeris coverage");
        return world.state();
    }

    Sample read(const State& state, const State& old) const {
        Sample result{state.time_s,state.mass_kg.at(pilot)-craft.dry_mass_kg,state.rows.at(pilot),
                primary==pilot ? Row{} : state.rows.at(primary),old.rows.at(pilot),
                primary==pilot ? Row{} : old.rows.at(primary)};
        // Include only massive bodies and explicitly requested test particles.
        for (auto i:context) result.context.emplace_back(old.ids.at(i),old.rows.at(i));
        return result;
    }

    void no_contacts(const Host& reviewed) const {
        for (const auto& hit : reviewed.events(0,"contact.begin"))
            require(std::find(hit.bodies.begin(),hit.bodies.end(),craft.body.id)==hit.bodies.end(),
                    "Jolt detected contact on the proposed path");
    }
};

std::set<double> grid(double now, double end, std::size_t count) {
    require(count>=1 && count<=512,"Invalid forecast sample budget");
    std::set<double> times{now,end};
    for (std::size_t i=1; i<count; ++i) times.insert(now+(end-now)*(double(i)/count));
    return times;
}

// A cruise request and the preview fork share these mandatory coast stops.
// The additional marks are for propagation only, not trajectory download.
double next_coast_stop(double now,double end,double epoch) {
    constexpr double stride=14.*86400.;
    const double stop=epoch+(std::floor((now-epoch)/stride)+1.)*stride;
    return stop>now ? std::min(end,stop) : end;
}

using Ledgers = std::map<Key,std::shared_ptr<Ledger>>;

struct Batch {
    Ledgers ledgers;
    std::vector<Input> inputs;
};

struct Pending {
    Craft craft;
    std::shared_ptr<Ledger> candidate;
    std::string token;
    std::uint64_t basis;
    double epoch, boundary;
    Clock::time_point deadline;
    std::optional<Batch> batch{};
};

// A background search operates exclusively on a fork. Only the session
// thread may turn a finished, selected review into a live confirmation.
struct SearchJob {
    const std::string id=random_id();
    const Clock::time_point start=Clock::now();
    Craft craft;
    std::uint64_t revision{};
    double epoch{};
    std::atomic<bool> stop{false};
    std::atomic<std::size_t> examined{},attempted{};
    std::mutex mutex;
    SearchStatus status;
    struct Result { Proposal proposal; std::shared_ptr<Ledger> ledger; };
    std::vector<Result> results;
    std::thread worker;
    ~SearchJob() {
        stop=true;
        if (worker.joinable()) worker.join();
    }

    void validate(const Host& host,const std::string& key) {
        require(id==key,"Stale search");
        if (epoch!=host.time_s() || revision!=host.revision()) {
            stop=true;
            throw std::invalid_argument("Stale search");
        }
        verify(host,craft.body);
    }
    void offer(const Proposal& plan,std::shared_ptr<Ledger> ledger,bool earliest,std::size_t count) {
        std::lock_guard<std::mutex> lock(mutex);
        auto rank=[&](const Proposal& p){
            return earliest ? std::make_pair(p.end_s,p.delta_v_m_s) : std::make_pair(p.delta_v_m_s,p.end_s);
        };
        for (const auto& old:results) {
            const auto& p=old.proposal;
            if (p.nodes.size()==plan.nodes.size() && std::abs(p.end_s-plan.end_s)<1.e-7 &&
                std::equal(p.nodes.begin(),p.nodes.end(),plan.nodes.begin(),[](const Node& a,const Node& b) {
                    return std::abs(a.at_s-b.at_s)<1.e-7 && std::abs(a.duration_s-b.duration_s)<1.e-7 &&
                           norm(sub(a.vector,b.vector))<1.e-6 && std::abs(a.end_thrust_n-b.end_thrust_n)<1.e-6;
                })) return;
        }
        ++status.reviewed;
        auto pos=std::lower_bound(results.begin(),results.end(),rank(plan),
            [&](const Result& a,const auto& score){return rank(a.proposal)<score;});
        if (pos!=results.end() || results.size()<count) {
            results.insert(pos,{plan,std::move(ledger)});
            if (results.size()>count) results.pop_back();
        }
    }
};

struct Goal {
    std::string kind;
    double boundary{}, end{}, target_radius{};
    std::size_t target{};
    Vec3 offset{};
    const orbit_planner::Solution* route{};
    bool capture{};
    bool match_velocity=true;
    Vec3 requested_velocity{};
    const orbit_planner::Branch* branch{};
    double min_altitude_m{};
};

// Unwrap the actual flight around the selected center, independently for
// each encounter. A local differential correction can jump to a different
// winding even when it still hits the target. Near alignment compare the
// continuous sweep with the requested branch, not floor(angle / 2pi).
struct ArcReview {
    const Trial& trial;
    const Goal& goal;
    double departure;
    std::size_t center,leg=0;
    double angle{},sample_by=std::numeric_limits<double>::infinity();
    std::optional<Vec3> previous;

    ArcReview(const Trial& t,const Goal& g,double start)
        : trial(t),goal(g),departure(start),center(g.route && !g.route->center.empty() ?
            slot(t.initial,g.route->center) : t.primary) {}

    void observe(const State& state) {
        if (state.time_s<departure || center==trial.pilot) return;
        const auto* branch=goal.branch;
        if (goal.route && !goal.route->center.empty()) branch=&goal.route->visits.at(leg).branch;
        if (!branch && goal.min_altitude_m==0.) return;
        const auto& primary=trial.bodies[center];
        const Relative rel(state.rows[trial.pilot],state.rows[center]);
        const auto distance=norm(rel.position);
        require(distance>=primary.radius_m+goal.min_altitude_m,"Reviewed periapsis too low");
        if (!branch || norm(branch->axis)==0.) return;
        // Limit angular advance between measurements even at periapsis.
        const double speed=std::max(norm(rel.velocity),std::sqrt(G*primary.gravity_mass_kg/distance));
        sample_by=state.time_s+.45*distance/speed;
        const auto projected=[](Vec3 r,Vec3 axis){
            return unit(cross(axis,cross(r,axis)));
        };
        const auto p=projected(rel.position,branch->axis);
        if (previous) {
            const auto dot=[](Vec3 a,Vec3 b){return a[0]*b[0]+a[1]*b[1]+a[2]*b[2];};
            angle+=std::atan2(dot(cross(*previous,p),branch->axis),dot(*previous,p));
        }
        previous=p;
        const auto end=goal.route ? goal.route->visits.at(leg).time_s : goal.end;
        if (state.time_s==end) {
            require(angle>=-1.e-6 && std::abs(angle-branch->sweep_rad)<std::acos(-1.),"Reviewed winding changed");
            if (state.time_s<goal.end) {
                ++leg;
                angle=0.;
                previous=projected(rel.position,goal.route->visits.at(leg).branch.axis);
            }
        }
    }
};

// Convert a set of trial inertial delta-v vectors to constant-thrust burns.
// For x = |dv| / ve, m_final = m_initial * exp(-x). The first moment of
// F / m(t) places the equivalent kick at duration * (1/(1-exp(-x)) - 1/x).
// Matching that moment as well as total delta-v is exact on a free coast.
std::vector<Node> powered(const Craft& craft, double initial_mass, const std::vector<Node>& kicks,
                          double boundary, double end) {
    const double ve=craft.isp_s*standard_gravity_m_s2;
    const double rated=craft.max_thrust_n*(1.-1.e-12);
    double available=initial_mass;
    double previous=boundary;
    std::vector<Node> burns;
    for (const auto& kick : kicks) {
        const double dv=norm(kick.vector);
        require(kick.frame==Frame::Inertial && kick.duration_s==0. && dv>0. && std::isfinite(dv),
                "Fitting requires nonzero inertial impulses");
        const double x=dv/ve;
        const double fraction=-std::expm1(-x);
        const double loss=available*fraction;
        const double duration=loss*ve/rated;
        require(duration>0. && duration<=end-boundary && available-loss>=craft.dry_mass_kg,
                "Insufficient time or fuel for finite thrust");
        const double center=x<.001 ? .5+x*(1./12.-x*x/720.) : 1./fraction-1./x;
        double start=std::max(boundary,kick.at_s-center*duration);
        if (start+duration>end) start=end-duration;
        require(start>=previous,"Finite burns overlap or exceed the allowed interval");
        double stop=std::min(end,start+duration);
        // Round the interval outward before computing thrust to avoid an
        // above-rating request at large absolute epochs.
        if (stop-start<duration) {
            if (stop<end) stop=std::nextafter(stop,end);
            else if (start>previous) start=std::nextafter(start,previous);
        }
        require(stop>start && start+(stop-start)<=end,"Unrepresentable finite burn");
        const auto thrust=scale(unit(kick.vector),loss*ve/(stop-start));
        require(norm(thrust)<=craft.max_thrust_n,"Insufficient thrust for this interval");
        burns.push_back({kick.id,start,stop-start,thrust});
        previous=start+(stop-start);
        available-=loss;
    }
    return burns;
}

// Fit the initial and terminal burns together. An impulse at either edge
// is expanded inward so the finite profile never starts before departure
// or finishes after the requested rendezvous.
std::vector<Node> fit_meeting(const Trial& trial,const Ledger& ledger,double boundary,double mass,
                              std::size_t other,double departure,double end,Vec3 offset,
                              const Meeting& settings,Vec3 kick,Vec3 stop) {
    const auto& craft=trial.craft;
    const int dimensions=settings.match_velocity ? 6 : 3;
    const double span=end-departure;
    const double weight=std::clamp(span,.1,500.);
    Row x{kick[0],kick[1],kick[2],stop[0],stop[1],stop[2]};
    const auto profile=[&](Row value) {
        std::vector<Node> impulses{{"",departure,0.,{value[0],value[1],value[2]}}};
        if (settings.match_velocity) impulses.push_back({"",end,0.,{value[3],value[4],value[5]}});
        impulses.erase(std::remove_if(impulses.begin(),impulses.end(),[](const auto& n){
            return norm(n.vector)<1.e-12;
        }),impulses.end());
        require(!impulses.empty(),"Empty powered meeting");
        return powered(craft,mass,impulses,departure,end);
    };
    const auto evaluate=[&](Row value) {
        auto nodes=profile(value);
        auto branch=trial.branch(end);
        auto plan=ledger;
        plan.revise(craft,nodes,boundary,end);
        trial.schedule(branch,boundary,plan);
        const auto state=trial.advance(branch,end);
        const Relative at(state.rows.at(trial.pilot),state.rows.at(other));
        const auto p=sub(at.position,offset),v=scale(sub(at.velocity,settings.velocity_m_s),weight);
        return Row{p[0],p[1],p[2],v[0],v[1],v[2]};
    };
    double best=std::numeric_limits<double>::infinity();
    Row previous=x;
    for (int i=0;i<14;++i) {
        const auto miss=evaluate(x);
        const double dx=std::hypot(miss[0],miss[1],miss[2]);
        const double dv=settings.match_velocity?std::hypot(miss[3],miss[4],miss[5]):0.;
        if (dx<.005 && dv<weight*.0001) return profile(x);
        const double error=std::hypot(dx,dv);
        if (error>=best) {
            for (int k=0;k<dimensions;++k) x[k]=(x[k]+previous[k])*.5;
            continue;
        }
        previous=x;
        best=error;
        orbit_planner::Matrix jac{};
        for (int k=0;k<dimensions;++k) {
            auto probe=x;
            const double delta=std::max(1.e-6,std::min(.001,.05/(k<3?span:weight)));
            probe[k]+=delta;
            const auto shifted=evaluate(probe);
            for (int j=0;j<dimensions;++j) jac[j][k]=(shifted[j]-miss[j])/delta;
        }
        const auto change=orbit_planner::correction(jac,miss,dimensions);
        for (int j=0;j<dimensions;++j) x[j]-=change[j];
    }
    throw std::invalid_argument("Powered meeting did not converge");
}

void validate_parameters(const Craft& c, const BodySpec& body, double mass) {
    require(body.gravity_mass_kg==0. && body.radius_m>0.,"Expected a dynamic craft with a collision shape");
    require(c.dry_mass_kg>0. && c.dry_mass_kg<=mass && c.isp_s>0. &&
            std::isfinite(c.isp_s) && c.max_thrust_n>0. && std::isfinite(c.max_thrust_n),
            "Invalid craft parameters");
}

bool same_craft(const Craft& a, const Craft& b) {
    return key(a.body)==key(b.body) && a.primary==b.primary && a.dry_mass_kg==b.dry_mass_kg &&
           a.isp_s==b.isp_s && a.max_thrust_n==b.max_thrust_n;
}

void validate_ship(const Craft& c, const Trial& trial, double boundary) {
    require(trial.host.contacts_enabled(),"Jolt is required for maneuver previews");
    validate_parameters(c,trial.bodies.at(trial.pilot),trial.mass());
    require(boundary>trial.now() && boundary>=trial.now()+lead_s && boundary<=trial.now()+trial.limit,
            "Expected a future boundary at least 50 ms ahead");
}

} // namespace

struct Forecast::Impl {
    Craft craft;
    Trial trial;
    double end, slice;
    std::size_t intervals, index=0;
    Host world;
    Impl(const Host& h,const Craft& c,double seconds,std::size_t n)
        : craft(c),trial(h,craft),end(trial.now()+seconds),slice(h.passive()?120.:.25),
          intervals(n),world(trial.branch(end)) {
        require(n>0 && trial.now()+seconds/n>trial.now(),"Unrepresentable forecast sampling interval");
    }
};

Forecast::Forecast(const Host& host,const Craft& c,double seconds,std::size_t intervals)
    :impl_(std::make_unique<Impl>(host,c,seconds,intervals)) {}
Forecast::~Forecast()=default;
bool Forecast::done() const { return impl_->index>impl_->intervals; }
double Forecast::progress() const {
    const auto& p=*impl_;
    return (p.world.time_s()-p.trial.now())/(p.end-p.trial.now());
}

std::vector<Sample> Forecast::next() {
    auto& p=*impl_;
    const auto& trial=p.trial;
    require(trial.now()==trial.host.time_s() && trial.initial.revision==trial.host.revision(),
            "Stale forecast");
    verify(trial.host,p.craft.body);
    const auto deadline=Clock::now()+std::chrono::milliseconds(180);
    // Keep JSON pages well below one frame. A page can also carry progress
    // alone when even one sample spans many physical integration windows.
    const auto rows=std::max<std::size_t>(1,20000/(trial.context.size()+3));
    std::vector<Sample> samples;
    while (!done() && samples.size()<rows) {
        const auto t=p.index==p.intervals ? p.end :
            trial.now()+(p.end-trial.now())*(double(p.index)/p.intervals);
        while (p.world.time_s()<t) {
            const auto start=Clock::now();
            const auto before=p.world.time_s();
            const double next=std::min(t,before+p.slice);
            require(next>before && p.world.advance_to(next).time_s==next,"Forecast outside coverage");
            const double dt=std::chrono::duration<double>(Clock::now()-start).count();
            p.slice=std::max(.05,(next-before)*std::clamp(.04/std::max(dt,1.e-6),.2,4.));
            if (Clock::now()>=deadline && next<t) return samples;
        }
        const auto state=p.world.state();
        samples.push_back(trial.read(state,state));
        ++p.index;
        if (Clock::now()>=deadline) break;
    }
    return samples;
}

std::vector<Sample> forecast(const Host& host, const Craft& c, double horizon_s, std::size_t intervals) {
    Forecast cursor(host,c,horizon_s,intervals);
    std::vector<Sample> result;
    while (!cursor.done()) {
        auto page=cursor.next();
        result.insert(result.end(),std::make_move_iterator(page.begin()),std::make_move_iterator(page.end()));
    }
    return result;
}

struct Planner::Impl {
    Ledgers accepted;
    std::optional<Pending> pending;
    std::unique_ptr<SearchJob> job;
    SearchJob* reporting=nullptr; // observer in a worker-owned Planner only

    void configure(Trial& trial,const orbit_planner::SearchOptions& options) {
        require(options.results && options.density && options.density<=9007199254740991ULL/128 &&
                options.budget_s>=0. && std::isfinite(options.budget_s) &&
                options.min_altitude_m>=0. && std::isfinite(options.min_altitude_m) &&
                (options.arcs.prograde || options.arcs.retrograde) &&
                (!options.arcs.max_revs || *options.arcs.max_revs>=options.arcs.min_revs),
                "Invalid search settings");
        trial.wall_limit_s=options.budget_s>0. ? options.budget_s : std::numeric_limits<double>::infinity();
        if (reporting) {
            trial.started=reporting->start;
            trial.poll=[this]{
                if (reporting->stop) throw std::runtime_error("Search stopped");
            };
        }
    }

    void offer(const Proposal& p,bool earliest,const orbit_planner::SearchOptions& options) {
        if (reporting) reporting->offer(p,pending->candidate,earliest,options.results);
    }

    // Every ship advances on the same clock. Retain the numerical stops of
    // other confirmed flights when reviewing a new one or changing pilots.
    std::set<double> stops(double now,double end,const Handle* pilot=nullptr) const {
        std::set<double> result;
        for (const auto& [owner,ledger]:accepted) {
            if (pilot && owner==key(*pilot)) continue;
            const auto& times=ledger->cruise_stops;
            auto it=std::upper_bound(times.begin(),times.end(),now);
            for (;it!=times.end() && *it<=end;++it) result.insert(*it);
        }
        return result;
    }

    Ledger basis(const Trial& trial, double boundary) {
        pending.reset();
        validate_ship(trial.craft,trial,boundary);
        const auto found = accepted.find(key(trial.craft.body));
        if (found==accepted.end()) return Ledger(trial.craft,trial.mass());
        const auto& old = *found->second;
        require(old.dry==trial.craft.dry_mass_kg &&
                std::abs(old.plan.mass_at(trial.now())-trial.mass())<=1.e-8,
                "Craft mass changed outside the accepted plan");
        return old;
    }

    Proposal review(const Trial& trial, Ledger ledger, std::vector<Node> suffix, const Goal& goal,
                    const Ledger* ideal=nullptr, Host* coast_display=nullptr) {
        const auto& craft = trial.craft;
        const auto boundary = goal.boundary, end = goal.end;
        require(end>=boundary,"The preview must include its effective boundary");
        ledger.revise(craft,suffix,boundary,end);
        // Only the comparison curve may use the detached Rail world. The
        // candidate always includes every ship, confirmed input and shape.
        const bool long_manual=goal.kind=="manual" && end-trial.now()>43200.;
        const bool torch=goal.route && goal.route->boost_end_s>0.;
        const bool limit_display=long_manual || torch || (goal.route && end-trial.now()>365.*86400.);
        std::optional<Host> baseline;
        if (!limit_display) baseline.emplace(coast_display ? std::move(*coast_display) : trial.branch(end));
        auto candidate = trial.branch(end);
        trial.schedule(candidate,boundary,ledger);
        std::set<double> times{trial.now(),boundary,end};
        std::map<double,Vec3> approach;
        if (goal.route) {
            const auto& visits=goal.route->visits;
            for (std::size_t i=0; i<visits.size(); ++i) {
                const auto& visit=visits[i];
                times.insert(visit.time_s);
                if (i+1<visits.size()) {
                    const auto span=std::min(visit.lead_s,.04*(visits[i+1].time_s-visit.time_s));
                    approach.emplace(visit.time_s,Vec3{});
                    times.insert(visit.time_s-span);
                    times.insert(visit.time_s+span);
                }
            }
        }
        std::optional<Host> impulse;
        if (ideal) {
            impulse.emplace(trial.branch(end));
            trial.schedule(*impulse,boundary,*ideal);
            for (const auto& n : ideal->nodes)
                if (n.at_s>=boundary && n.at_s<=end) times.insert(n.at_s);
        }
        for (const auto& n : ledger.nodes) {
            if (n.at_s>=trial.now() && n.at_s<=end) times.insert(n.at_s);
            const double stop = n.at_s+n.duration_s;
            if (stop>=trial.now() && stop<=end) times.insert(stop);
        }
        std::size_t points=torch || long_manual ? 128 : 64;
        const auto turns=goal.branch ? goal.branch->revolutions : 0;
        if (turns) points=std::max(points,std::min<std::size_t>(512,16*(turns+1)));
        if (goal.route) for (const auto& visit:goal.route->visits)
            points=std::max(points,std::min<std::size_t>(512,16*(visit.branch.revolutions+1)));
        // A user node can be a few ulps from a displayed grid value.
        // Drop the optional drawing sample, never the physical boundary.
        for (double t : grid(trial.now(),end,points)) {
            const auto right=times.lower_bound(t);
            if (right!=times.end() && *right-t<1.e-7) continue;
            if (right!=times.begin() && t-*std::prev(right)<1.e-7) continue;
            times.insert(t);
        }
        Proposal out;
        out.kind=goal.kind;
        out.plan_id=ledger.id;
        out.revision=ledger.revision;
        out.boundary_s=boundary;
        out.end_s=out.arrival_s=end;
        out.nodes=std::move(suffix);
        out.limited_baseline=limit_display;
        ArcReview arc(trial,goal,out.nodes.empty()?end:out.nodes.front().at_s);
        State state;
        for (const double t : times) {
            if (goal.route || long_manual || goal.kind=="rendezvous") {
                while (candidate.time_s()<t) {
                    const auto stop=std::min(arc.sample_by,next_coast_stop(candidate.time_s(),t,trial.now()));
                    if (stop==t) break;
                    require(stop>candidate.time_s(),"Unrepresentable orbit sampling interval");
                    ledger.cruise_stops.push_back(stop);
                    arc.observe(trial.advance(candidate,stop));
                }
                ledger.cruise_stops.push_back(t);
            }
            state=trial.advance(candidate,t);
            arc.observe(state);
            if (baseline && coast_display) {
                // The display world has no fleet slots. Rail primaries are
                // prescribed and watched ships come from the full checkpoint.
                const auto coast=trial.advance(*baseline,t);
                out.samples.push_back(trial.read(state,state));
                out.samples.back().baseline=coast.rows.at(slot(coast,craft.body.id));
            } else if (baseline) {
                out.samples.push_back(trial.read(state,trial.advance(*baseline,t)));
            } else {
                out.samples.push_back(trial.read(state,state));
                out.samples.back().has_baseline=t<=(long_manual ? boundary : out.nodes.front().at_s) &&
                    (t<out.nodes.front().at_s || out.nodes.front().duration_s>0.);
            }
            if (impulse) {
                const auto reference=trial.advance(*impulse,t);
                out.samples.back().ideal=reference.rows.at(trial.pilot);
                if (trial.primary!=trial.pilot) out.samples.back().ideal_primary=reference.rows.at(trial.primary);
            }
            require(std::abs(state.mass_kg.at(trial.pilot)-ledger.plan.mass_at(t))<=1.e-8,
                    "Propulsion ledger differs from the accepted physical state");
            if (goal.route) {
                const auto& visits=goal.route->visits;
                for (std::size_t i=0;i<visits.size();++i) {
                    const auto& visit=visits[i];
                    const auto j=slot(state,visit.id);
                    const auto& b=trial.bodies.at(j);
                    const Relative rel(state.rows.at(trial.pilot),state.rows.at(j));
                    if (t==visit.time_s) {
                        const double radius=norm(rel.position);
                        const double error=std::abs(radius-visit.radius_m);
                        const auto radial=unit(rel.position);
                        const auto v=rel.velocity;
                        const auto drift=std::abs(radial[0]*v[0]+radial[1]*v[1]+radial[2]*v[2]);
                        require(error<=500. && drift<=1.,"Reviewed encounter missed the requested periapsis");
                        out.encounters.push_back({visit.id,t,radius-b.radius_m,norm(v),0.});
                        out.altitude_m=radius-b.radius_m;
                        out.relative_speed_m_s=norm(v);
                        out.miss_m=std::max(out.miss_m,error);
                        if (i+1==visits.size() && goal.capture)
                            require(std::abs(norm(v)-std::sqrt(G*b.gravity_mass_kg/radius))<=1.,
                                    "Reviewed arrival missed circular capture");
                    }
                    if (i+1==visits.size()) continue;
                    const auto span=std::min(visit.lead_s,.04*(visits[i+1].time_s-visit.time_s));
                    if (t==visit.time_s-span) approach.at(visit.time_s)=unit(rel.velocity);
                    if (t==visit.time_s+span) {
                        const auto a=approach.at(visit.time_s),d=unit(rel.velocity);
                        out.encounters.at(i).turn_rad=std::atan2(norm(cross(a,d)),a[0]*d[0]+a[1]*d[1]+a[2]*d[2]);
                    }
                }
            }
        }
        trial.no_contacts(candidate);
        const auto& final=out.samples.back();
        const auto mass=state.mass_kg.at(trial.pilot);
        out.remaining_kg=final.fuel_kg;
        out.fuel_kg=trial.mass()-mass;
        out.total_fuel_kg=out.fuel_kg;
        out.delta_v_m_s=craft.isp_s*standard_gravity_m_s2*std::log(trial.mass()/mass);
        if (goal.route) {
            require(out.encounters.size()==goal.route->visits.size(),"Missing encounter samples");
            out.candidates=goal.route->candidates;
            out.minimum_estimate=goal.route->minimum_estimate;
            out.earliest_estimate=goal.route->earliest_estimate;
            out.affordable=goal.route->affordable;
            out.available_dv=goal.route->available_dv;
            if (torch) {
                out.torch=true;
                out.boost_end_s=goal.route->boost_end_s;
                out.brake_start_s=goal.route->brake_start_s;
                const auto turn=std::find_if(out.nodes.begin(),out.nodes.end(),[&](const Node& node) {
                    return node.at_s==out.brake_start_s;
                });
                require(turn!=out.nodes.end() && turn!=out.nodes.begin(),"Missing torch braking arc");
                out.boost_n=norm(out.nodes.front().vector);
                out.brake_n=norm(turn->vector);
                const auto a=unit(out.nodes.front().vector),b=unit(turn->vector);
                out.turn_rad=std::atan2(norm(cross(a,b)),a[0]*b[0]+a[1]*b[1]+a[2]*b[2]);
            }
        } else if (trial.pilot!=trial.primary) {
            const Relative relative(final.state,final.primary);
            const auto radius=norm(relative.position);
            out.altitude_m=radius-trial.bodies[trial.primary].radius_m;
            if (goal.kind=="transfer") {
                out.miss_m=std::abs(radius-goal.target_radius);
                const double speed=std::sqrt(G*trial.bodies[trial.primary].gravity_mass_kg/radius);
                out.relative_speed_m_s=norm(sub(relative.velocity,scale(relative.tangent(),speed)));
                require(out.miss_m<=std::max(1.,goal.target_radius*1.e-4) && out.relative_speed_m_s<.01,
                        "Circular transfer missed the requested orbit");
            }
        }
        if (goal.kind=="rendezvous") {
            const Relative arrival(final.state,state.rows.at(goal.target));
            out.miss_m=norm(sub(arrival.position,goal.offset));
            out.relative_speed_m_s=norm(arrival.velocity);
            out.clearance_m=norm(arrival.position)-trial.bodies[trial.pilot].radius_m-trial.bodies[goal.target].radius_m;
            out.velocity_error_m_s=norm(sub(arrival.velocity,goal.requested_velocity));
            require(out.clearance_m>0. && out.miss_m<.05 && (!goal.match_velocity || out.velocity_error_m_s<.001),
                    "Rendezvous did not converge");
        }
        if (ideal) {
            const Relative error(final.ideal,final.state);
            out.miss_m=norm(error.position);
            out.relative_speed_m_s=norm(error.velocity);
            require(out.miss_m<=.05 && out.relative_speed_m_s<=.001,
                    "Finite thrust missed the impulse target");
        }
        trial.budget();
        out.elapsed_s=trial.elapsed();
        out.token=random_id();
        pending.emplace(Pending{craft,std::make_shared<Ledger>(std::move(ledger)),out.token,
                                trial.initial.revision,trial.now(),boundary,Clock::now()+std::chrono::seconds(120)});
        return out;
    }
};

Planner::Planner() : impl_(std::make_unique<Impl>()) {}
Planner::~Planner() = default;
void Planner::invalidate() { impl_->pending.reset(); impl_->job.reset(); }

std::string Planner::start_search(const Host& host,const Craft& c,SearchTask task) {
    invalidate();
    verify(host,c.body);
    auto job=std::make_unique<SearchJob>();
    job->craft=c;
    job->epoch=host.time_s();
    job->revision=host.revision();
    job->worker=std::thread([job=job.get(),task=std::move(task),point=host.checkpoint(),
                             accepted=impl_->accepted]() {
        std::string error;
        try {
            Host fork=Host::fork_forecast(point);
            Planner local;
            local.impl_->reporting=job;
            for (const auto& [old,ledger]:accepted) {
                if (std::get<0>(old)!=job->craft.body.world) continue;
                auto handle=fork.handle(std::get<1>(old));
                require(handle.generation==std::get<2>(old),"Stale search");
                local.impl_->accepted.emplace(key(handle),ledger);
            }
            auto craft=job->craft;
            craft.body=fork.handle(craft.body.id);
            if (auto j=std::get_if<Journey>(&task)) local.journey(fork,craft,*j);
            else {
                const auto& m=std::get<RendezvousTask>(task);
                local.rendezvous(fork,craft,fork.handle(m.target),m.clearance,m.duration,m.settings);
            }
        } catch (const std::exception& e) { error=e.what(); }
          catch (...) { error="Search failed"; }
        std::lock_guard<std::mutex> lock(job->mutex);
        job->status.done=true;
        job->status.stopped=job->stop;
        job->status.timed_out=error=="Preview time budget exceeded";
        if (job->results.empty()) job->status.error=error.empty() ? "No Lambert branches" : error;
        job->status.elapsed_s=std::chrono::duration<double>(Clock::now()-job->start).count();
    });
    impl_->job=std::move(job);
    return impl_->job->id;
}

SearchStatus Planner::poll_search(const Host& host,const std::string& id,bool stop) {
    require(bool(impl_->job),"Stale search");
    auto& job=*impl_->job;
    job.validate(host,id);
    std::lock_guard<std::mutex> lock(job.mutex);
    if (stop && !job.status.done) job.stop=true;
    auto status=job.status;
    status.examined=job.examined;
    status.attempted=job.attempted;
    if (!status.done) status.elapsed_s=std::chrono::duration<double>(Clock::now()-job.start).count();
    for (const auto& result:job.results) {
        const auto& p=result.proposal;
        status.choices.push_back({p.nodes.front().at_s,p.end_s,p.delta_v_m_s,p.fuel_kg,p.method,p.branches});
    }
    return status;
}

Proposal Planner::select(const Host& host,const std::string& id,std::size_t index) {
    impl_->pending.reset();
    require(bool(impl_->job),"Stale search");
    auto& job=*impl_->job;
    job.validate(host,id);
    std::lock_guard<std::mutex> lock(job.mutex);
    require(job.status.done && index<job.results.size() && host.contacts_enabled(),"Stale search");
    require(Clock::now()<=job.start+std::chrono::duration<double>(job.status.elapsed_s+120.),
            "Search choices expired");
    const auto& choice=job.results[index];
    auto out=choice.proposal;
    out.token=random_id();
    impl_->pending.emplace(Pending{job.craft,choice.ledger,out.token,job.revision,job.epoch,
        out.boundary_s,Clock::now()+std::chrono::seconds(120)});
    return out;
}

Proposal Planner::manual(Host& h, const Craft& c, std::vector<Node> nodes, double boundary, double horizon,
                         double coverage_end_s) {
    invalidate();
    require(!nodes.empty(),"Use an explicit abort to clear future maneuvers");
    Trial trial(h,c);
    if (coverage_end_s>0.) trial.limit=coverage_end_s-trial.now();
    if (horizon>43200.) trial.wall_limit_s=70.;
    trial.other_stops=impl_->stops(trial.now(),trial.now()+horizon,&c.body);
    auto ledger=impl_->basis(trial,boundary);
    return impl_->review(trial,std::move(ledger),std::move(nodes),{"manual",boundary,trial.now()+horizon});
}

Proposal Planner::fleet(Host& h, const Craft& pilot, const std::vector<Craft>& ships,
                        double delay, double duration, double thrust, double stop) {
    invalidate();
    require(h.time_s()==0. && h.passive() && impl_->accepted.empty(),
            "Fleet preview requires an untouched deployment and idle controllers");
    require(!ships.empty() && ships.size()<=1000 && delay>=lead_s && duration>0. &&
            delay+duration>delay && delay+duration<=stop && stop<=86400. &&
            thrust>0. && std::isfinite(thrust),"Invalid fleet burn or time budget");
    Trial trial(h,pilot);
    // This dedicated benchmark permits a longer preview than ordinary
    // large-world editing, with a single bounded control interval per craft.
    trial.limit=stop;
    validate_ship(pilot,trial,delay);
    Batch batch;
    batch.inputs.reserve(ships.size());
    std::map<std::string,std::size_t> slots;
    for (std::size_t i=0; i<trial.initial.ids.size(); ++i) slots.emplace(trial.initial.ids[i],i);
    std::vector<std::size_t> indices;
    indices.reserve(ships.size());
    for (const auto& c : ships) {
        verify(h,c.body);
        const auto i=slots.at(c.body.id);
        const auto mass=trial.initial.mass_kg[i];
        validate_parameters(c,trial.bodies.at(i),mass);
        require(!c.primary.empty() && c.primary!=c.body.id && slots.count(c.primary),
                "Missing fleet reference body");
        if (i==trial.pilot) require(same_craft(c,pilot),"Pilot hardware does not match the fleet");
        auto ledger=std::make_shared<Ledger>(c,mass);
        std::vector<Node> node{{"sustain",delay,duration,{0.,thrust,0.},Frame::RTN}};
        ledger->revise(c,node,delay,stop);
        require(batch.ledgers.emplace(key(c.body),ledger).second,"Duplicate fleet participant");
        indices.push_back(i);
        batch.inputs.push_back(ledger->plan.inputs().at(0));
    }
    const auto selected=batch.ledgers.find(key(pilot.body));
    require(selected!=batch.ledgers.end(),"Pilot missing from fleet");
    const auto ledger=selected->second;
    auto baseline=trial.branch(stop);
    auto candidate=trial.branch(stop);
    candidate.schedule_many(channel,batch.inputs);
    Proposal out;
    out.kind="fleet";
    out.plan_id=ledger->id;
    out.revision=ledger->revision;
    out.nodes=ledger->nodes;
    out.boundary_s=delay;
    out.arrival_s=delay+duration;
    out.end_s=stop;
    auto times=grid(0.,stop,32);
    times.insert(delay);
    times.insert(delay+duration);
    for (const auto t : times) {
        const auto state=trial.advance(candidate,t);
        out.samples.push_back(trial.read(state,trial.advance(baseline,t)));
        for (auto i:trial.context) {
            if (trial.bodies[i].gravity_mass_kg==0.)
                out.samples.back().fleet_context.emplace_back(state.ids.at(i),state.rows.at(i));
        }
        const auto active=std::clamp(t-delay,0.,duration);
        long double consumed=0.;
        for (std::size_t j=0; j<ships.size(); ++j) {
            const auto i=indices[j];
            const double used=trial.initial.mass_kg[i]-state.mass_kg[i];
            const double expected=thrust*active/(ships[j].isp_s*standard_gravity_m_s2);
            require(std::abs(used-expected)<=1.e-8 && state.mass_kg[i]>=ships[j].dry_mass_kg,
                    "Unexpected per-craft mass during fleet preview");
            consumed+=used;
        }
        out.total_fuel_kg=static_cast<double>(consumed);
    }
    require(candidate.events(0,"contact.begin").empty(),"Jolt detected contact in the fleet");
    require(candidate.events(0,"force.begin").size()==ships.size() &&
            candidate.events(0,"force.end").size()==ships.size(),"Incomplete fleet execution");
    out.remaining_kg=out.samples.back().fuel_kg;
    const double mass=pilot.dry_mass_kg+out.remaining_kg;
    out.fuel_kg=trial.mass()-mass;
    out.delta_v_m_s=pilot.isp_s*standard_gravity_m_s2*std::log(trial.mass()/mass);
    const auto& last=out.samples.back();
    out.altitude_m=norm(Relative(last.state,last.primary).position)-trial.bodies.at(trial.primary).radius_m;
    trial.budget();
    out.elapsed_s=trial.elapsed();
    out.token=random_id();
    impl_->pending.emplace(Pending{pilot,ledger,out.token,trial.initial.revision,0.,delay,
                                   Clock::now()+std::chrono::seconds(120),std::move(batch)});
    return out;
}

Proposal Planner::fit(Host& h, const Craft& c, std::vector<Node> ideal, double boundary, double horizon) {
    invalidate();
    require(!ideal.empty() && ideal.size()<=8,"Expected one to eight impulses for fitting");
    const Trial trial(h,c);
    auto ledger=impl_->basis(trial,boundary);
    const auto end=trial.now()+horizon;
    require(std::isfinite(end) && end>boundary,"The burn needs a positive preview interval");
    auto reference=ledger;
    reference.revise(c,ideal,boundary,end);
    const auto before=ledger.plan.mass_at(boundary,Side::Left);
    auto burns=powered(c,before,ideal,boundary,end);

    // A single pulse has no independent braking vector. Use its exact
    // mass-weighted centroid and require the same endpoint verification.
    if (ideal.size()>=2) {
        const auto endpoint=[&](const Ledger& proposal) {
            auto fork=trial.branch(end);
            trial.schedule(fork,boundary,proposal);
            return trial.advance(fork,end).rows.at(trial.pilot);
        };
        const auto target=endpoint(reference);
        const auto shoot=[&](std::vector<Node> inputs) {
            auto candidate=ledger;
            candidate.revise(c,inputs,boundary,end);
            return endpoint(candidate);
        };
        const auto component=[](auto& nodes,int i)->double& {
            return (i<3 ? nodes.front() : nodes.back()).vector[i%3];
        };
        for (int iteration=0; iteration<3; ++iteration) {
            const auto actual=shoot(burns);
            const Relative error(target,actual);
            if (norm(error.position)<.025 && norm(error.velocity)<.0005) break;
            orbit_planner::Matrix matrix{};
            Row residual{};
            for (int j=0; j<6; ++j) {
                auto probe=ideal;
                const double step=std::max(1.e-4,std::abs(component(probe,j))*1.e-5);
                component(probe,j)+=step;
                const auto perturbed=shoot(powered(c,before,probe,boundary,end));
                for (int i=0; i<6; ++i) matrix[i][j]=(perturbed[i]-actual[i])/step;
                residual[j]=target[j]-actual[j];
            }
            const auto update=orbit_planner::correction(matrix,residual);
            for (int i=0; i<6; ++i) component(ideal,i)+=update[i];
            burns=powered(c,before,ideal,boundary,end);
        }
    }
    return impl_->review(trial,std::move(ledger),std::move(burns),{"fit",boundary,end},&reference);
}

Proposal Planner::abort(Host& h, const Craft& c, double boundary) {
    invalidate();
    const Trial trial(h,c);
    auto ledger=impl_->basis(trial,boundary);
    require(ledger.active(boundary) || std::any_of(ledger.nodes.begin(),ledger.nodes.end(),
            [&](const auto& n){ return n.at_s==boundary; }),"No active plan at this boundary");
    return impl_->review(trial,std::move(ledger),{},{"abort",boundary,boundary});
}

Proposal Planner::transfer(Host& h, const Craft& c, double altitude, double departure) {
    invalidate();
    const Trial trial(h,c);
    auto ledger=impl_->basis(trial,departure);
    const auto& planet=trial.bodies.at(trial.primary);
    const double mu=G*planet.gravity_mass_kg;
    require(trial.primary!=trial.pilot && mu>0 && planet.radius_m>0 && std::isfinite(altitude) &&
            altitude>trial.bodies.at(trial.pilot).radius_m,"Invalid transfer orbit");
    const double goal=planet.radius_m+altitude;
    auto coast=trial.branch(departure);
    coast.replace_channel_at(coast.handle(c.body.id),channel,departure,{});
    const auto before=trial.advance(coast,departure);
    const Relative initial(before.rows[trial.pilot],before.rows[trial.primary]);
    const double r0=norm(initial.position);
    require(r0>planet.radius_m && std::abs(goal-r0)>1.,"Start and destination must be distinct orbits");
    const double axis=(r0+goal)/2.;
    const double end=departure+std::acos(-1.)*std::sqrt(axis*axis*axis/mu);
    auto outbound=trial.branch(end);
    const double speed=std::sqrt(mu*(2./r0-1./axis));
    const auto injection=sub(scale(initial.tangent(),speed),initial.velocity);
    std::vector<Node> nodes{{"",departure,0.,injection}};
    auto trial_plan=ledger;
    trial_plan.revise(c,nodes,departure,end);
    trial.schedule(outbound,departure,trial_plan);
    const auto endpoint=trial.advance(outbound,end);
    const Relative arrival(endpoint.rows[trial.pilot],endpoint.rows[trial.primary]);
    // Use the propagated arrival state, including perturbations, to aim the
    // second kick. Verify the combined plan again before issuing a token.
    const double circular=std::sqrt(mu/norm(arrival.position));
    const auto brake=sub(scale(arrival.tangent(),circular),arrival.velocity);
    nodes.push_back({"",end,0.,brake});
    return impl_->review(trial,std::move(ledger),std::move(nodes),{"transfer",departure,end,goal});
}

Proposal Planner::journey(Host& h,const Craft& c,const Journey& path) {
    invalidate();
    Trial trial(h,c);
    require(h.passive() && path.background.mode==Mode::Rail && !path.background.rail_sha256.empty() &&
            std::isfinite(path.coverage_s) && path.coverage_s>trial.now(),
            "Transfers require idle controllers and a verified long Rail");
    // The search needs only the selected test particle and the prescribed
    // ephemeris. Re-anchor corrections and review on the actual fleet branch.
    trial.limit=path.coverage_s-trial.now();
    impl_->configure(trial,path.search);
    trial.other_stops=impl_->stops(trial.now(),path.coverage_s,&c.body);
    auto ledger=impl_->basis(trial,path.departure_s);
    require(!ledger.active(trial.now()) && trial.primary!=trial.pilot,
            "Finish or cancel the previous trajectory before interbody planning");
    const auto& initial=trial.initial.rows.at(trial.pilot);
    BodySpec pilot=trial.bodies.at(trial.pilot);
    std::copy_n(initial.begin(),3,pilot.position_m.begin());
    std::copy_n(initial.begin()+3,3,pilot.velocity_m_s.begin());
    pilot.inertial_mass_kg=trial.mass();
    pilot.epoch_s=trial.now();
    orbit_planner::Request request{path.background,pilot,c.primary,path.target,path.via,
        trial.now(),path.departure_s,path.flight_s,path.coverage_s,path.altitude_m,
        c.dry_mass_kg,c.isp_s*standard_gravity_m_s2,c.max_thrust_n,
        path.optimize,path.capture,path.finite,path.auto_via};
    request.min_flight=path.min_flight_s;
    request.max_flight=path.max_flight_s;
    request.wait=path.wait_s;
    request.reserve=path.reserve_kg;
    request.max_dv=path.max_dv_m_s;
    request.earliest=path.earliest;
    request.correction_fraction=path.correction_fraction;
    request.torch=path.torch;
    request.burn_duration_s=path.burn_duration_s;
    request.brake_duration_s=path.brake_duration_s;
    request.thrust_n=path.thrust_n;
    request.acceleration_m_s2=path.acceleration_m_s2;
    request.search=path.search;
    if (impl_->reporting) request.progress=[this](std::size_t n,std::size_t attempts){
        impl_->reporting->examined=n;
        impl_->reporting->attempted=attempts;
    };
    const auto state_at=[&](double t,const std::vector<orbit_planner::Action>& prefix,double arrival) {
        if (t==trial.now()) return initial;
        auto world=trial.branch(t);
        std::set<double> stops{t};
        if (t>path.departure_s) stops.insert(path.departure_s);
        for (const double mark:grid(trial.now(),arrival,64))
            if (mark>trial.now() && mark<t) stops.insert(mark);
        std::vector<Node> inputs;
        for (const auto& a:prefix) {
            inputs.push_back({"",a.time_s,a.duration_s,a.vector});
            stops.insert(a.time_s);
            stops.insert(a.time_s+a.duration_s);
        }
        auto prefix_ledger=ledger;
        prefix_ledger.revise(c,inputs,path.departure_s,arrival);
        trial.schedule(world,path.departure_s,prefix_ledger);
        for (const auto stop:stops) {
            while (world.time_s()<stop) trial.advance(world,next_coast_stop(world.time_s(),stop,trial.now()));
        }
        trial.no_contacts(world);
        return world.state().rows.at(trial.pilot);
    };
    auto display=path.background;
    display.contacts=false;
    display.initial_time_s=trial.now();
    display.window_s=21600.;
    pilot.orientation_xyzw=trial.initial.orientations_xyzw[trial.pilot];
    pilot.angular_velocity_rad_s=trial.initial.angular_velocity_rad_s[trial.pilot];
    Proposal proposal;
    const auto review=[&](const orbit_planner::Solution& route) {
        std::vector<Node> nodes;
        for (const auto& action:route.commands)
            nodes.push_back({"",action.time_s,action.duration_s,action.vector,Frame::Inertial,action.end_thrust_n});
        const double arrival=route.visits.back().time_s;
        std::optional<Host> comparison;
        if (!path.torch && arrival-trial.now()<=365.*86400.)
            comparison.emplace(display,std::vector<BodySpec>{pilot});
        proposal=impl_->review(trial,ledger,std::move(nodes),
                               {"journey",path.departure_s,arrival,0.,0,{},&route,path.capture,true,{},nullptr,
                                path.torch?0.:path.search.min_altitude_m},
                               nullptr,comparison ? &*comparison : nullptr);
        if (proposal.delta_v_m_s>route.available_dv+1.e-6 || proposal.remaining_kg<path.reserve_kg-1.e-7) {
            impl_->pending.reset();
            throw std::invalid_argument("Reviewed route exceeds budget");
        }
        proposal.method=path.torch?"torch":"lambert";
        if (!path.torch) for (const auto& visit:route.visits) proposal.branches.push_back(visit.branch);
        impl_->offer(proposal,path.earliest,path.search);
    };
    if (!impl_->reporting) {
        request.search.results=1;
        request.search.continuous=false;
    }
    orbit_planner::solve(request,[&]{ trial.budget(); },state_at,review);
    return proposal;
}

Proposal Planner::rendezvous(Host& h,const Craft& c,const Handle& target,double clearance,
                             double duration,const Meeting& settings) {
    invalidate();
    Trial trial(h,c);
    impl_->configure(trial,settings.search);
    const double first=settings.departure_s>0. ? settings.departure_s : trial.now()+lead_s;
    auto ledger=impl_->basis(trial,first);
    verify(h,target);
    const auto j=slot(trial.initial,target.id);
    require(j!=trial.pilot && trial.bodies[j].gravity_mass_kg==0. && trial.bodies[j].radius_m>0.,
            "Invalid meeting target");
    const double low=settings.min_flight_s>0. ? settings.min_flight_s : duration;
    const double limit=settings.cutoff_s>0. ? settings.cutoff_s : std::numeric_limits<double>::infinity();
    const double latest=std::min(first+settings.wait_s,limit-low);
    const double end_limit=std::min(latest+duration,limit);
    require(clearance>0. && std::isfinite(clearance) && std::isfinite(end_limit) &&
            std::isfinite(duration) && low>=1. && duration>=low && latest>=first &&
            settings.search.density>0 && settings.search.results>0,"Invalid meeting window");
    const auto ve=c.isp_s*standard_gravity_m_s2;
    // All candidates replace the same unexecuted suffix. Waiting implies
    // coasting after this boundary, including for the final review.
    const double mass=ledger.plan.mass_at(first,Side::Left);
    require(std::isfinite(settings.reserve_kg) && settings.reserve_kg>=0. &&
            c.dry_mass_kg+settings.reserve_kg<=mass,"Invalid fuel reserve");
    double allowance=ve*std::log(mass/(c.dry_mass_kg+settings.reserve_kg));
    if (settings.max_dv_m_s>=0.) allowance=std::min(allowance,settings.max_dv_m_s);
    const auto surface=trial.bodies[trial.pilot].radius_m+trial.bodies[j].radius_m;
    const bool central=trial.primary!=trial.pilot;
    const auto mu=central ? G*trial.bodies[trial.primary].gravity_mass_kg : 0.;
    auto arcs=settings.search.arcs;
    if (mu>0.) arcs.minimum_radius_m=trial.bodies[trial.primary].radius_m+
                                    std::max(settings.search.min_altitude_m,trial.bodies[trial.pilot].radius_m);
    trial.other_stops=impl_->stops(trial.now(),end_limit,&c.body);
    const auto poll=[&]{trial.budget();};
    const auto relative_row=[&](const State& state,std::size_t i) {
        Row row=state.rows.at(i);
        if (central) for (int k=0;k<6;++k) row[k]-=state.rows.at(trial.primary)[k];
        return row;
    };
    auto coast=trial.branch(end_limit);
    coast.replace_channel_at(coast.handle(c.body.id),channel,first,{});
    const auto start=trial.advance(coast,first);
    const auto body=relative_row(start,trial.pilot),other=relative_row(start,j);
    require(norm(Relative(body,other).position)>surface,"Meeting starts in contact");
    const double period=orbit_planner::orbital_period(body,mu);
    const auto density=settings.search.density;
    std::set<double> departures{first,latest};
    if (latest>first) {
        const auto nodes=orbit_planner::node_times(body,other,mu,latest-first,poll);
        // The node line repeats twice per revolution. Distribute samples
        // over the full date window instead of multiplying two long grids.
        if (!nodes.empty()) {
            const auto count=std::min<std::size_t>(nodes.size(),8*density);
            for (std::size_t i=0;i<count;++i) {
                const auto k=count==1 ? 0 : std::size_t((nodes.size()-1)*(double(i)/(count-1)));
                departures.insert(first+nodes[k]);
            }
        }
        // Cover the whole date interval and a full local parking revolution.
        for (std::size_t k=1;k<=8*density;++k) {
            poll();
            departures.insert(first+(latest-first)*(double(k)/(8*density)));
            if (period<latest-first) departures.insert(first+period*(double(k)/(8*density)));
        }
    }
    struct Option {
        double departure,end,estimate;
        Vec3 offset;
        orbit_planner::MeetingSeed seed;
    };
    const auto better=[&](const Option& a,const Option& b) {
        if ((a.estimate<=allowance)!=(b.estimate<=allowance)) return a.estimate<=allowance;
        if (settings.earliest && a.end!=b.end) return a.end<b.end;
        if (a.estimate!=b.estimate) return a.estimate<b.estimate;
        return std::tie(a.end,a.departure)<std::tie(b.end,b.departure);
    };
    std::vector<Option> options;
    std::size_t examined=0;
    const auto shortlist=std::max<std::size_t>(settings.search.results,128*density);
    double minimum=std::numeric_limits<double>::infinity(),earliest=0.;
    std::size_t affordable=0;
    struct Pair { Row craft,target; };
    std::map<double,Pair> launches;
    // Recompute the phasing geometry at each launch. The target may have
    // changed orbit while the controlled spacecraft waited.
    for (const auto departure:departures) {
        const auto state=trial.advance(coast,departure);
        launches[departure]={relative_row(state,trial.pilot),relative_row(state,j)};
    }
    // A shared coast supplies all arrival states, including any maneuvers
    // already scheduled on the target.
    std::map<double,std::vector<double>> arrivals;
    for (const double departure:departures) {
        const double high=std::min(duration,limit-departure);
        if (high<low) continue;
        std::set<double> times{low,high};
        if (high>low) {
            for (std::size_t i=1;i<16*density;++i) {
                poll();
                const double f=double(i)/(16*density);
                times.insert(low*std::pow(high/low,f));
                times.insert(low+(high-low)*f);
            }
            const auto& launch=launches.at(departure);
            for (const auto t:orbit_planner::phasing_times(launch.craft,launch.target,mu,low,high,poll))
                times.insert(t);
            if (std::isfinite(period)) {
                const auto increment=period/(4.*density);
                for (auto t=std::ceil(low/increment)*increment;t<=high && t+increment>t;t+=increment) {
                    poll();
                    if (t>=low) times.insert(t);
                }
            }
        }
        double last=-1.;
        for (const auto dt:times) {
            const auto end=departure+dt;
            if (end<=departure || end>end_limit || end-last<1.e-7) continue;
            arrivals[end].push_back(departure);
            last=end;
        }
    }
    if (latest>first) {
        coast=trial.branch(end_limit);
        coast.replace_channel_at(coast.handle(c.body.id),channel,first,{});
    }
    for (auto& [end,starts]:arrivals) {
        const auto state=trial.advance(coast,end);
        const Pair finish{relative_row(state,trial.pilot),relative_row(state,j)};
        for (const double departure:starts) {
            poll();
            const auto& initial=launches.at(departure);
            const auto delta=Relative(initial.craft,initial.target).position;
            if (norm(delta)<=surface) continue;
            // After a long coast the initial inertial line of sight can
            // point through the other hull. Approach from the side that
            // the free flight would occupy at the selected arrival.
            const auto terminal=Relative(finish.craft,finish.target).position;
            const bool orbital=mu>0. && end-departure>.05*period && norm(terminal)>surface;
            const auto offset=scale(unit(orbital?terminal:delta),surface+clearance);
            orbit_planner::MeetingGeometry geometry{initial.craft,initial.target,finish.craft,finish.target,
                offset,settings.velocity_m_s,mu,end-departure};
            for (auto seed:orbit_planner::meeting_seeds(geometry,arcs,poll)) {
                const double estimate=norm(seed.impulse)+(settings.match_velocity?norm(seed.brake):0.);
                if (!std::isfinite(estimate)) continue;
                minimum=std::min(minimum,estimate);
                if (estimate<=allowance) {
                    ++affordable;
                    if (!earliest) earliest=end;
                }
                ++examined;
                const Option option{departure,end,estimate,offset,seed};
                if (settings.search.continuous) options.push_back(option);
                else if (options.size()<shortlist || better(option,options.front())) {
                    if (options.size()==shortlist) {
                        std::pop_heap(options.begin(),options.end(),better);
                        options.pop_back();
                    }
                    options.push_back(option);
                    std::push_heap(options.begin(),options.end(),better);
                }
            }
            if (impl_->reporting) impl_->reporting->examined=examined;
        }
    }
    require(!options.empty(),"No Lambert branches");
    std::stable_sort(options.begin(),options.end(),better);
    std::string failure="Rendezvous did not converge";
    std::size_t tries=0;
    std::optional<Proposal> best;
    for (const auto& option:options) {
        poll();
        ++tries;
        if (impl_->reporting) impl_->reporting->attempted=tries;
        const double end=option.end,departure=option.departure,dt=end-departure;
        const auto offset=option.offset;
        try {
            auto endpoint=[&](Vec3 dv){
                auto branch=trial.branch(end);
                std::vector<Node> nodes{{"",departure,0.,dv}};
                auto plan=ledger;
                plan.revise(c,nodes,first,end);
                trial.schedule(branch,first,plan);
                const auto arrival=trial.advance(branch,end);
                return Relative(arrival.rows[trial.pilot],arrival.rows[j]);
            };
            auto injection=option.seed.impulse;
            double previous_error=std::numeric_limits<double>::infinity();
            Vec3 prior=injection;
            for (int pass=0;pass<14;++pass) {
                const auto relative=endpoint(injection);
                const auto miss=sub(relative.position,offset);
                const double error=norm(miss);
                if (error<std::min(.005,clearance*.25)) {
                    // Check the corrected injection, not just its approximate seed.
                    if (mu>0.) {
                        const auto& row=launches.at(departure).craft;
                        const Vec3 p{row[0],row[1],row[2]},v{row[3],row[4],row[5]};
                        const Vec3 speed{v[0]+injection[0],v[1]+injection[1],v[2]+injection[2]};
                        const auto h0=cross(p,v),h1=cross(p,speed);
                        const bool forward=h0[0]*h1[0]+h0[1]*h1[1]+h0[2]*h1[2]>=0.;
                        require(forward?arcs.prograde:arcs.retrograde,"Wrong meeting direction");
                        if (settings.search.min_altitude_m>0. || option.seed.branch.revolutions)
                            require(orbit_planner::periapsis(p,speed,mu)>=arcs.minimum_radius_m,
                                    "Meeting periapsis too low");
                    }
                    const auto brake=sub(settings.velocity_m_s,relative.velocity);
                    const double dv=norm(injection)+(settings.match_velocity?norm(brake):0.);
                    require(dv<=allowance+1.e-7,"Meeting exceeds budget");
                    std::vector<Node> nodes{{"",departure,0.,injection}};
                    if (settings.match_velocity) nodes.push_back({"",end,0.,brake});
                    if (settings.finite) nodes=fit_meeting(trial,ledger,first,mass,j,departure,end,
                                                          offset,settings,injection,brake);
                    auto out=impl_->review(trial,ledger,std::move(nodes),
                        {"rendezvous",first,end,0.,j,offset,nullptr,false,settings.match_velocity,settings.velocity_m_s,
                         &option.seed.branch,settings.search.min_altitude_m});
                    out.delta_v_m_s=ve*std::log(mass/(out.remaining_kg+c.dry_mass_kg));
                    if (out.remaining_kg<settings.reserve_kg-1.e-7 || out.delta_v_m_s>allowance+1.e-6) {
                        impl_->pending.reset();
                        throw std::invalid_argument("Meeting exceeds budget");
                    }
                    out.candidates=examined;
                    out.affordable=affordable;
                    out.available_dv=allowance;
                    out.minimum_estimate=minimum;
                    out.earliest_estimate=earliest;
                    switch (option.seed.kind) {
                        case orbit_planner::SeedKind::Local: out.method="local"; break;
                        case orbit_planner::SeedKind::Hill: out.method="hill"; break;
                        case orbit_planner::SeedKind::Phasing: out.method="phasing"; break;
                        case orbit_planner::SeedKind::Lambert: out.method="lambert"; break;
                    }
                    if (out.method=="lambert" || out.method=="phasing") out.branches.push_back(option.seed.branch);
                    if (!impl_->reporting) return out;
                    impl_->offer(out,settings.earliest,settings.search);
                    if (!best) best=out;
                    if (!settings.search.continuous && impl_->reporting->results.size()>=settings.search.results)
                        return *best;
                    break;
                }
                if (error>=previous_error) {
                    for (int k=0;k<3;++k) injection[k]=.5*(injection[k]+prior[k]);
                    continue;
                }
                previous_error=error;
                prior=injection;
                if (pass==0 && dt<90.) {
                    injection=sub(injection,scale(miss,1./dt));
                    continue;
                }
                orbit_planner::Matrix jac{};
                for (int k=0;k<3;++k) {
                    auto dv=injection;
                    const double step=std::max(.1/dt,1.e-6);
                    dv[k]+=step;
                    const auto delta=sub(endpoint(dv).position,relative.position);
                    for (int axis=0;axis<3;++axis) jac[axis][k]=delta[axis]/step;
                }
                const auto change=orbit_planner::correction(jac,{miss[0],miss[1],miss[2],0.,0.,0.},3);
                for (int k=0;k<3;++k) injection[k]-=change[k];
            }
        } catch (const std::invalid_argument& error) { failure=error.what(); }
    }
    if (best) return *best;
    if (!affordable || failure=="Meeting exceeds budget" || failure=="Insufficient propellant")
        throw std::invalid_argument("Meeting budget: "+std::to_string(minimum)+" / "+std::to_string(allowance));
    throw std::invalid_argument(failure);
}

Status Planner::confirm(Host& h, const Craft& c, const std::string& token, bool confirmed) {
    require(confirmed && impl_->pending && token==impl_->pending->token,"Confirmation and fresh token required");
    auto& p=*impl_->pending;
    verify(h,c.body);
    require(same_craft(c,p.craft) &&
            p.epoch==h.time_s() && p.basis==h.revision() && Clock::now()<p.deadline && h.contacts_enabled(),
            "Preview no longer matches the live world");
    // Prepare bookkeeping before the physical switch. No operation that can
    // allocate memory runs between a successful switch and token consumption.
    if (p.batch) {
        require(h.passive() && impl_->accepted.empty(),"Fleet deployment is no longer idle");
        h.schedule_many(channel,p.batch->inputs);
        impl_->accepted.swap(p.batch->ledgers);
    } else {
        auto replacement=impl_->accepted;
        replacement[key(c.body)]=p.candidate;
        h.replace_channel_at(c.body,channel,p.boundary,p.candidate->plan.suffix());
        impl_->accepted.swap(replacement);
    }
    invalidate();
    return status(h,c);
}

std::set<double> Planner::cruise_stops(const Host& h,double end) const {
    return impl_->stops(h.time_s(),end);
}

double Planner::next_cruise_stop(const Host& h,double target) const {
    const double now=h.time_s();
    double next=std::numeric_limits<double>::infinity();
    for (const auto& item:impl_->accepted) {
        const auto& marks=item.second->cruise_stops;
        const auto it=std::upper_bound(marks.begin(),marks.end(),now);
        if (it!=marks.end()) next=std::min(next,*it);
    }
    // The isolated long-range branch also takes six-hour substeps between
    // markers. Pausing on an intermediate frame should not add a new knot.
    return std::isfinite(next) ? std::min({target,next,now+21600.}) : 0.;
}

Status Planner::status(const Host& h, const Craft& c) const {
    verify(h,c.body);
    const auto state=h.state();
    const auto mass=state.mass_kg.at(slot(state,c.body.id));
    Status result;
    result.remaining_kg=mass-c.dry_mass_kg;
    const auto it=impl_->accepted.find(key(c.body));
    if (it!=impl_->accepted.end()) {
        const auto& old=*it->second;
        result.plan_id=old.id;
        result.revision=old.revision;
        result.nodes=old.nodes;
        result.remaining_kg=mass-old.dry;
        result.consumed_kg=old.plan.initial_mass_kg()-mass;
        result.active=old.active(state.time_s);
    }
    return result;
}
} // namespace orbit_game
