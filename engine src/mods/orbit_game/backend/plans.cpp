#include "plans.hpp"
#include "propulsion.hpp"
#include "mission.hpp"

#include <algorithm>
#include <chrono>
#include <cmath>
#include <map>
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

    Ledger(const Craft& c, double mass)
        : id(random_id()), dry(c.dry_mass_kg), plan(c.body.id,dry,mass-dry) {}

    bool active(double now) const {
        return std::any_of(nodes.begin(),nodes.end(),[&](const auto& n) {
            return n.at_s+n.duration_s>now;
        });
    }

    void revise(const Craft& c, std::vector<Node>& suffix, double boundary, double end) {
        require(suffix.size()<=128,"At most 128 maneuver nodes per proposal");
        std::set<std::string> locked;
        nodes.erase(std::remove_if(nodes.begin(),nodes.end(),[&](const auto& n) {
            return n.at_s>=boundary;
        }),nodes.end());
        for (auto& n : nodes) {
            if (n.at_s+n.duration_s>boundary) n.duration_s = boundary-n.at_s;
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
                require(size>0 && size<=c.max_thrust_n,"Thrust outside craft rating");
                moves.emplace_back(Burn{n.at_s,c.isp_s,n.vector,{{0.,size},{n.duration_s,size}},n.frame,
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
    const Clock::time_point started = Clock::now();
    const Host& host;
    const Craft& craft;
    State initial;
    std::vector<BodySpec> bodies;
    std::size_t pilot, primary;
    HostCheckpoint snapshot;
    double limit;
    double wall_limit_s=20.;
    std::vector<std::size_t> context;

    Trial(const Host& h, const Craft& c)
        : host(h), craft(c), initial(h.state()), bodies(h.specification()),
          pilot(slot(initial,c.body.id)), primary(c.primary.empty() ? pilot : slot(initial,c.primary)),
          snapshot(h.checkpoint()) {
        verify(host,c.body);
        require(bodies.size()==initial.rows.size() && bodies.at(pilot).id==c.body.id &&
                (craft.primary.empty() || bodies.at(primary).id==craft.primary),"Invalid physical roster");
        limit = bodies.size()<=32 ? 43200. : bodies.size()<=512 ? 7200. : 120.;
        for (size_t i=0;i<bodies.size();++i)
            if (i!=pilot && (i==primary || bodies[i].gravity_mass_kg>0. ||
                std::find(c.watched.begin(),c.watched.end(),initial.ids[i])!=c.watched.end()))
                context.push_back(i);
    }

    double now() const { return initial.time_s; }
    double mass() const { return initial.mass_kg.at(pilot); }
    double elapsed() const { return std::chrono::duration<double>(Clock::now()-started).count(); }
    void budget() const {
        if (!(elapsed()<wall_limit_s)) throw std::runtime_error("Preview time budget exceeded");
    }

    Host branch(double end) const {
        budget();
        require(std::isfinite(end) && end>now() && end<=now()+limit,"Preview horizon outside scene budget");
        auto trial = Host::fork_forecast(snapshot);
        require(trial.mods().empty() || end<=now()+60.,"Active controllers limit previews to 60 seconds");
        return trial;
    }

    void schedule(Host& w, double boundary, const Ledger& next) const {
        w.replace_channel_at(w.handle(craft.body.id),channel,boundary,next.plan.suffix());
    }

    State advance(Host& world, double t) const {
        budget();
        // Bound the uninterrupted work spent in an isolated long flight.
        // The default 30 s engine window, controls and all event stops remain
        // authoritative. In particular a live controller can have short periods.
        const bool controlled=!world.mods().empty();
        const double slice=controlled ? 1. : (wall_limit_s>20. ? 21600. : 120.);
        while (world.time_s()<t) {
            const double next=std::min(t,world.time_s()+slice);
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

struct Goal {
    std::string kind;
    double boundary{}, end{}, target_radius{};
    std::size_t target{};
    Vec3 offset{};
    const orbit_planner::Solution* route{};
    bool capture{};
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

std::vector<Sample> forecast(const Host& host, const Craft& c, double horizon_s, std::size_t intervals) {
    const Trial trial(host,c);
    const double end = trial.now()+horizon_s;
    auto world = trial.branch(end);
    std::vector<Sample> samples;
    for (const auto t : grid(trial.now(),end,intervals)) {
        const auto state = trial.advance(world,t);
        samples.push_back(trial.read(state,state));
    }
    return samples;
}

struct Planner::Impl {
    Ledgers accepted;
    std::optional<Pending> pending;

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
        // Interbody coasts have one unforced craft. Only the detached comparison
        // curve can omit event collection. The proposal itself always uses the
        // exact checkpoint with every collision shape and real Jolt checks.
        auto baseline = coast_display ? std::move(*coast_display) : trial.branch(end);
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
        // A user node can be a few ulps from a displayed grid value.
        // Drop the optional drawing sample, never the physical boundary.
        for (double t : grid(trial.now(),end,64)) {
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
        State state;
        for (const double t : times) {
            state=trial.advance(candidate,t);
            const auto old=trial.advance(baseline,t);
            out.samples.push_back(trial.read(state,old));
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
            require(out.miss_m<.05 && out.relative_speed_m_s<.001,"Rendezvous did not converge");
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
void Planner::invalidate() { impl_->pending.reset(); }

Proposal Planner::manual(Host& h, const Craft& c, std::vector<Node> nodes, double boundary, double horizon) {
    invalidate();
    require(!nodes.empty(),"Use an explicit abort to clear future maneuvers");
    const Trial trial(h,c);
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
    // This solver models exactly one test particle over prescribed ephemeris.
    // All previous craft inputs must be settled before the new departure search.
    trial.limit=path.coverage_s-trial.now();
    trial.wall_limit_s=70.;
    auto ledger=impl_->basis(trial,path.departure_s);
    require(!ledger.active(trial.now()) && trial.bodies.size()<=32 && trial.primary!=trial.pilot,
            "Finish or cancel the previous trajectory before interbody planning");
    const auto& initial=trial.initial.rows.at(trial.pilot);
    BodySpec pilot=trial.bodies.at(trial.pilot);
    std::copy_n(initial.begin(),3,pilot.position_m.begin());
    std::copy_n(initial.begin()+3,3,pilot.velocity_m_s.begin());
    pilot.inertial_mass_kg=trial.mass();
    orbit_planner::Request request{path.background,pilot,c.primary,path.target,path.via,
        trial.now(),path.departure_s,path.flight_s,path.coverage_s,path.altitude_m,
        c.dry_mass_kg,c.isp_s*standard_gravity_m_s2,c.max_thrust_n,
        path.optimize,path.capture,path.finite,path.auto_via};
    const auto route=orbit_planner::solve(request,[&]{ trial.budget(); });
    std::vector<Node> nodes;
    for (const auto& action:route.commands)
        nodes.push_back({"",action.time_s,action.duration_s,action.vector});
    const double arrival=route.visits.back().time_s;
    auto display=path.background;
    display.contacts=false;
    display.initial_time_s=trial.now();
    display.window_s=21600.;
    pilot.epoch_s=trial.now();
    pilot.orientation_xyzw=trial.initial.orientations_xyzw[trial.pilot];
    pilot.angular_velocity_rad_s=trial.initial.angular_velocity_rad_s[trial.pilot];
    Host comparison(display,{pilot});
    require(comparison.state().ids==trial.initial.ids,"Unexpected transfer roster");
    return impl_->review(trial,std::move(ledger),std::move(nodes),
                         {"journey",path.departure_s,arrival,0.,0,{},&route,path.capture},nullptr,&comparison);
}

Proposal Planner::rendezvous(Host& h, const Craft& c, const Handle& target, double clearance, double duration) {
    invalidate();
    const Trial trial(h,c);
    const auto departure=trial.now()+lead_s;
    auto ledger=impl_->basis(trial,departure);
    verify(h,target);
    const auto j=slot(trial.initial,target.id);
    require(j!=trial.pilot && trial.bodies[j].gravity_mass_kg==0. && trial.bodies[j].radius_m>0 &&
            std::isfinite(clearance) && clearance>0 && duration>=1. && duration<=600.,
            "Expected another dynamic craft, positive clearance and a 1-600 second transfer");
    const double end=departure+duration;
    auto coast=trial.branch(end);
    coast.replace_channel_at(coast.handle(c.body.id),channel,departure,{});
    const auto start=trial.advance(coast,departure);
    const Relative initial(start.rows[trial.pilot],start.rows[j]);
    const auto offset=scale(unit(initial.position),trial.bodies[trial.pilot].radius_m+
                              trial.bodies[j].radius_m+clearance);
    // Short-range shooting: propagate both bodies including their existing
    // controllers. Correct the inertial departure kick using the final miss.
    const auto future=trial.advance(coast,end);
    const Relative free(future.rows[trial.pilot],future.rows[j]);
    auto injection=scale(sub(offset,free.position),1./duration);
    for (int pass=0; pass<8; ++pass) {
        auto outbound=trial.branch(end);
        std::vector<Node> nodes{{"",departure,0.,injection}};
        auto trial_plan=ledger;
        trial_plan.revise(c,nodes,departure,end);
        trial.schedule(outbound,departure,trial_plan);
        const auto arrival=trial.advance(outbound,end);
        const Relative relative(arrival.rows[trial.pilot],arrival.rows[j]);
        const auto miss=sub(relative.position,offset);
        if (norm(miss)<.005) {
            nodes.push_back({"",end,0.,scale(relative.velocity,-1.)});
            return impl_->review(trial,std::move(ledger),std::move(nodes),
                                 {"rendezvous",departure,end,0.,j,offset});
        }
        injection=sub(injection,scale(miss,1./duration));
    }
    throw std::invalid_argument("No nearby rendezvous converged in the search budget");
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
