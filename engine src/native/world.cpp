#include <orbit/engine.hpp>
#include "kernel.hpp"
#include "program.hpp"
#include <algorithm>
#include <atomic>
#include <cmath>
#include <iterator>
#include <limits>
#include <stdexcept>
#include <utility>

namespace orbit {
namespace {
using detail::Kernel;
using detail::SolverImage;
using detail::Geometry;
using detail::Schedule;
using detail::Interval;
using detail::Touching;
using detail::Slots;
using Generations = std::unordered_map<std::string,std::uint64_t>;
constexpr std::size_t max_rows = 262144;
std::atomic<std::uint64_t> next_world{1};

void require(bool valid, const char* reason) {
    if (!valid) throw std::invalid_argument(reason);
}

void validate(const WorldSpec& spec, const std::vector<BodySpec>& dynamic) {
    require(spec.mode==Mode::NBody || spec.mode==Mode::Rail,"Invalid gravity mode");
    require(std::isfinite(spec.initial_time_s) && spec.initial_time_s>=0 &&
            std::isfinite(spec.softening_m*spec.softening_m) && spec.softening_m>=0 &&
            std::isfinite(spec.window_s) && spec.window_s>0,"Invalid time or softening");
    if (spec.mode==Mode::NBody)
        require(spec.rail_path.empty() && spec.rail_sha256.empty() && !spec.origin,
                "Rail settings in an N-body world");
    else require(!spec.rail_path.empty(),"Missing Rail");
    std::set<std::string> unique;
    for (const auto& b:dynamic) {
        require(!b.id.empty() && b.id.find_first_not_of(" \t\r\n")!=std::string::npos &&
                std::none_of(b.id.begin(),b.id.end(),[](unsigned char c){return c<32;}) &&
                unique.insert(b.id).second,"Invalid or duplicate ID");
        require(std::isfinite(b.inertial_mass_kg) && b.inertial_mass_kg>0 &&
                std::isfinite(b.gravity_mass_kg) && b.gravity_mass_kg>=0,"Invalid mass");
        require(spec.mode!=Mode::Rail || b.gravity_mass_kg==0.,"Rail overlays must not source gravity");
        for (const auto& v:{b.position_m,b.velocity_m_s})
            for (double x:v) require(std::isfinite(x),"Invalid Cartesian state");
    }
}

struct Layout {
    std::vector<BodySpec> bodies;
    std::size_t rails;
    Slots slots;
    Geometry geometry;
    Layout(const Kernel& kernel, const std::vector<BodySpec>& dynamic,const ContactQuery* query)
        : bodies(kernel.rail_bodies()), rails(bodies.size()), geometry(assemble(dynamic), rails,query) {}

    const std::vector<BodySpec>& assemble(const std::vector<BodySpec>& dynamic) {
        bodies.insert(bodies.end(),dynamic.begin(),dynamic.end());
        require(bodies.size()<max_rows,"Roster exceeds trajectory budget");
        for (std::size_t i=0;i<bodies.size();++i)
            require(slots.emplace(bodies[i].id,i).second,"Duplicate ID or Rail ID collision");
        return bodies;
    }
    std::vector<BodySpec> dynamics() const {
        return {bodies.begin()+rails,bodies.end()};
    }
};

struct Physical {
    std::unique_ptr<Kernel> kernel;
    Layout layout;
    Schedule schedule;
    Interval interval;
    detail::Rotation rotation;

    Physical(const WorldSpec& spec, const std::vector<BodySpec>& dynamic, double time,
             const std::vector<Input>& inputs, const SolverImage* saved,const ContactQuery* query)
        : kernel(std::make_unique<Kernel>(spec,dynamic,time,saved)),
          layout(*kernel,dynamic,query),
          schedule(layout.bodies,layout.rails,layout.slots,layout.geometry,inputs),
          interval(at(schedule,time)), rotation(layout.bodies,layout.rails,time) {
        for (std::size_t i=layout.rails;i<layout.bodies.size();++i) {
            const auto m=layout.bodies[i].inertial_mass_kg;
            layout.geometry.validate_mass_range(i,m,m);
        }
        kernel->configure(interval.rows,false);
    }
    Interval at(const Schedule& plan, double time) const {
        return plan.at(layout.bodies,layout.rails,layout.slots,time);
    }
};

void publish(std::vector<Event>& journal, std::vector<Event>& staged, std::uint64_t base) {
    if (staged.empty()) return;
    if (journal.capacity()-journal.size()<staged.size())
        journal.reserve(std::max(journal.size()*2,journal.size()+staged.size()));
    for (auto& e:staged) {
        e.sequence=base+journal.size()+1;
        journal.push_back(std::move(e));
    }
}

void apply_boundary(Physical& p, const Schedule& schedule, double t, std::size_t first,
                    std::vector<Event>& events) {
    const auto it=schedule.boundaries.find(t);
    if (it==schedule.boundaries.end()) return;
    // All jumps are specified in inertial coordinates. Apply their sum to
    // each body once, between closing and opening continuous intervals.
    std::map<std::size_t,Vec3> jumps;
    for (auto i:it->second) {
        if (i<first) continue;
        const auto& cmd=schedule.commands[i];
        if (!std::holds_alternative<Impulse>(cmd) && detail::end(cmd)==t)
            events.push_back({0,t,std::holds_alternative<Torque>(cmd) ? "torque.end" : "force.end",
                              {detail::target(cmd)},{},detail::channel(cmd)});
    }
    for (auto i:it->second) {
        if (i<first) continue;
        if (const auto* impulse=std::get_if<Impulse>(&schedule.commands[i])) {
            auto& sum=jumps[p.layout.slots.at(impulse->body_id)-p.layout.rails];
            for (int j=0;j<3;++j) sum[j]+=impulse->delta_v_m_s[j];
            events.push_back({0,t,"impulse",{impulse->body_id},{},impulse->channel});
        }
    }
    for (const auto& [slot,delta]:jumps) p.kernel->kick(slot,delta);
    for (auto i:it->second) {
        if (i<first) continue;
        const auto& cmd=schedule.commands[i];
        if (!std::holds_alternative<Impulse>(cmd) && detail::start(cmd)==t)
            events.push_back({0,t,std::holds_alternative<Torque>(cmd) ? "torque.begin" : "force.begin",
                              {detail::target(cmd)},{},detail::channel(cmd)});
    }
}
} // namespace

struct Checkpoint::Data {
    WorldSpec spec;
    std::optional<ContactQuery> query;
    std::vector<BodySpec> dynamic;
    std::vector<Input> inputs;
    std::shared_ptr<const SolverImage> simulation;
    Generations generation;
    Touching touching;
    detail::Rotation rotation;
    double time{}, tick_epoch{};
    std::uint64_t ticks{}, revision{};
};

struct World::Impl {
    const std::uint64_t id = next_world.fetch_add(1);
    WorldSpec spec;
    std::optional<ContactQuery> query;
    Generations generation;
    Touching touching;
    std::vector<Event> journal;
    std::uint64_t journal_base{};
    std::unique_ptr<Physical> physics;
    std::unique_ptr<detail::JoltContacts> jolt;
    double tick_epoch{};
    std::uint64_t ticks{}, revision{};

    explicit Impl(const Checkpoint::Data& d,const ContactQuery* filter=nullptr)
        : spec(d.spec), query(filter ? std::optional<ContactQuery>(*filter) : d.query),
          generation(d.generation), touching(d.touching),
          tick_epoch(d.tick_epoch), ticks(d.ticks), revision(d.revision) {
        validate(spec,d.dynamic);
        if (filter) {
            // A fresh query starts its own overlap history.
            touching.clear();
            if (query->body.empty()) {
                require(query->against.empty(),"Missing contact query body");
                spec.contacts=false;
                query.reset();
            }
        }
        physics=std::make_unique<Physical>(spec,d.dynamic,d.time,d.inputs,d.simulation.get(),query ? &*query : nullptr);
        if (d.simulation) physics->rotation=d.rotation;
        if (spec.mode==Mode::Rail) spec.rail_sha256=physics->kernel->rail_digest();
        for (const auto& b:physics->layout.bodies) generation.try_emplace(b.id,1);
        if (spec.contacts) jolt=std::make_unique<detail::JoltContacts>(spec.jolt_executable,query.has_value());
    }

    Physical& active() const {
        if (!physics->kernel) throw std::runtime_error("Unrecoverable world, restore a checkpoint");
        return *physics;
    }

    void restore() {
        auto& p=*physics;
        try {
            p.kernel->rollback(p.interval.rows);
        } catch (...) {
            p.kernel.reset();
            throw;
        }
    }

    void update(std::vector<Input> inputs, std::size_t first_new, double minimum) {
        auto& p=active();
        const double now=p.kernel->time_s();
        for (std::size_t i=first_new;i<inputs.size();++i) {
            require(detail::start(inputs[i])>=minimum,"Cannot change executed history");
            if (spec.mode==Mode::Rail)
                require(detail::end(inputs[i])<=p.kernel->rail_end(),"Input past Rail coverage");
        }
        Schedule candidate(p.layout.bodies,p.layout.rails,p.layout.slots,p.layout.geometry,std::move(inputs));
        auto interval=p.at(candidate,now);
        p.kernel->prepare_rollback();
        try {
            std::vector<Event> staged;
            apply_boundary(p,candidate,now,first_new,staged);
            // A future-only revision must leave the current IAS15 history intact.
            p.kernel->configure(interval.rows,!staged.empty());
            publish(journal,staged,journal_base);
            p.interval=std::move(interval);
            p.schedule=std::move(candidate);
            ++revision;
        } catch (...) {
            restore();
            throw;
        }
    }

    std::vector<Handle> edit(const std::vector<BodySpec>& additions,const std::set<std::string>& remove) {
        auto& p=active();
        const double now=p.kernel->time_s();
        auto gen=generation;
        auto retained=touching;
        std::vector<Handle> handles;
        std::vector<Event> staged;
        std::vector<BodySpec> dynamic;
        std::vector<Input> inputs;
        const auto state=p.kernel->state();
        for (std::size_t i=p.layout.rails;i<p.layout.bodies.size();++i) {
            auto body=p.layout.bodies[i];
            if (remove.count(body.id)) {
                staged.push_back({0,now,"body.removed",{body.id},{}});
                continue;
            }
            std::copy_n(state[i].begin(),3,body.position_m.begin());
            std::copy_n(state[i].begin()+3,3,body.velocity_m_s.begin());
            dynamic.push_back(std::move(body));
        }
        for (const auto& b:additions) {
            handles.push_back({id,b.id,++gen[b.id]});
            staged.push_back({0,now,"body.created",{b.id},{}});
            dynamic.push_back(b);
        }
        for (auto cmd:p.schedule.commands) {
            const bool expired=detail::end(cmd)<=now;
            if (remove.count(detail::target(cmd))) {
                require(expired,"Object has active or pending inputs");
                continue;
            }
            if (auto f=std::get_if<Force>(&cmd); f && remove.count(f->reference_body_id)) {
                require(expired,"A frame still references this object");
                // Preserve historical mass evolution without binding a retired slot.
                f->reference_body_id.clear();
                f->frame=Frame::Inertial;
            }
            inputs.push_back(std::move(cmd));
        }
        for (auto i=retained.begin();i!=retained.end();) {
            if (remove.count(i->first) || remove.count(i->second)) i=retained.erase(i);
            else ++i;
        }
        validate(spec,dynamic);
        auto candidate=std::make_unique<Physical>(spec,dynamic,now,inputs,nullptr,query ? &*query : nullptr);
        candidate->rotation=p.rotation;
        candidate->rotation.rebind(candidate->layout.bodies,candidate->layout.rails,now);
        publish(journal,staged,journal_base);
        physics.swap(candidate);
        generation.swap(gen);
        touching.swap(retained);
        ++revision;
        return handles;
    }

    void sweep(double begin, double stop, std::vector<double> grid, Touching& overlaps,
               std::vector<Event>& events,const detail::RotationWindow& angular) {
        const auto& p=active();
        const auto width=p.layout.bodies.size();
        if (!jolt || width<2 || width==p.layout.rails) return;
        if (p.layout.rails && (query || stop-begin>10.) && overlaps.empty() &&
            p.kernel->rail_clearance(p.layout.bodies,p.layout.geometry.included())) return;
        const auto& slots=p.layout.geometry.contact_slots();
        if (slots.size()<2) return;
        grid.push_back(begin);
        p.layout.geometry.add_edges(begin,stop,grid,&angular);
        const auto from=std::upper_bound(p.schedule.edges.begin(),p.schedule.edges.end(),begin);
        const auto to=std::lower_bound(from,p.schedule.edges.end(),stop);
        grid.insert(grid.end(),from,to);
        // Keep all original IAS15 endpoints. Add a maximum one-second
        // chord and each Rail knot, without changing the integration grid.
        const double count=std::ceil(stop-begin);
        if (count>1'000'000) throw std::length_error("Reduce contact window length");
        for (std::size_t i=1;i<count;++i) grid.push_back(begin+(stop-begin)*i/count);
        if (p.layout.rails) {
            auto dt=p.kernel->rail_dt(), start=p.kernel->rail_start();
            double index=std::floor((begin-start)/dt)+1;
            double next=start+index*dt;
            while (next<stop) {
                if (next>begin) grid.push_back(next);
                const double following=start+(++index)*dt;
                if (grid.size()>2'000'000 || following<=next)
                    throw std::length_error("Rail contact grid exceeds window budget");
                next=following;
            }
        }
        std::sort(grid.begin(),grid.end());
        grid.erase(std::unique(grid.begin(),grid.end()),grid.end());
        const auto stride=std::max<std::size_t>(1,max_rows/slots.size()-1);
        for (std::size_t first=0;first+1<grid.size();first+=stride) {
            const std::vector<double> times(grid.begin()+first,
                    grid.begin()+std::min(first+stride+1,grid.size()));
            auto hits=p.layout.geometry.sweep(*jolt,times,p.kernel->sample(times,&slots),
                                              p.interval.masses(times,slots),overlaps,&angular);
            events.insert(events.end(),std::make_move_iterator(hits.begin()),
                          std::make_move_iterator(hits.end()));
        }
    }

    using Accept = std::function<void(double,const std::vector<Event>&)>;

    // Only controlled worlds rotate completed input segments out of the
    // schedule. Preserve the original basis of in-flight mass polynomials.
    struct Controls {
        std::vector<BodySpec> bodies;
        std::optional<Schedule> schedule;
        Interval interval;
        std::size_t first_new{};
        bool exchanged=false;

        void exchange(Physical& p) noexcept {
            p.layout.bodies.swap(bodies);
            std::swap(p.schedule,*schedule);
            std::swap(p.interval,interval);
            exchanged=!exchanged;
        }

        void prepare(Physical& p, double now, const std::vector<std::string>& renew,
                     const std::vector<Input>& inputs, std::vector<Event>& staged) {
            auto owned=[&](const Input& cmd) {
                const auto& owner=detail::channel(cmd).source;
                return std::find(renew.begin(),renew.end(),owner)!=renew.end();
            };
            if (inputs.empty() && std::none_of(p.schedule.commands.begin(),p.schedule.commands.end(),
                    [&](const auto& cmd){ return owned(cmd) || detail::end(cmd)<=now; })) return;
            bodies=p.layout.bodies;
            const auto masses=p.interval.masses({now});
            std::vector<Input> merged;
            bool reset=false;
            for (const auto& cmd:p.schedule.commands) {
                if (detail::end(cmd)<=now) continue;
                if (owned(cmd)) {
                    if (detail::start(cmd)<=now) {
                        reset=true;
                        staged.push_back({0,now,"input.revoked",{detail::target(cmd)},{},detail::channel(cmd)});
                    }
                    continue;
                }
                merged.push_back(cmd);
            }
            for (std::size_t i=p.layout.rails;i<bodies.size();++i)
                bodies[i].inertial_mass_kg=masses[i];
            for (const auto& cmd:merged) {
                const auto* f=std::get_if<Force>(&cmd);
                if (f && f->mass_kg && f->start_s<=now)
                    bodies[p.layout.slots.at(f->body_id)].inertial_mass_kg=f->mass_kg->front();
            }
            first_new=merged.size();
            for (const auto& cmd:inputs) {
                require(owned(cmd) && detail::start(cmd)>=now &&
                        detail::end(cmd)<=p.kernel->rail_end(),"Invalid control ownership or epoch");
                merged.push_back(cmd);
            }
            schedule.emplace(bodies,p.layout.rails,p.layout.slots,p.layout.geometry,std::move(merged));
            interval=schedule->at(bodies,p.layout.rails,p.layout.slots,now);
            apply_boundary(p,*schedule,now,first_new,staged);
            p.kernel->configure(interval.rows,reset || !staged.empty());
            exchange(p);
        }
    };

    Progress advance(double target, const Accept* accept=nullptr,
                     const std::vector<std::string>& renew={},const std::vector<Input>& inputs={},
                     bool single=false,bool orbit_only=false) {
        auto& p=active();
        require(inputs.empty() || !renew.empty(),"Inputs require an owning control source");
        const auto limit=spec.mode==Mode::Rail ? p.kernel->rail_end() :
                         std::numeric_limits<double>::infinity();
        require(std::isfinite(target) && target>=p.kernel->time_s(),"Expected a finite forward epoch");
        target=std::min(target,limit);
        while (p.kernel->time_s()<target || accept) {
            const auto begin=p.kernel->time_s();
            p.kernel->prepare_rollback();
            auto overlaps=touching;
            std::vector<Event> staged;
            Controls control;
            try {
                if (accept && !renew.empty()) control.prepare(p,begin,renew,inputs,staged);
                const auto finish=[&](double stop) {
                    if (accept) {
                        if (journal.capacity()-journal.size()<staged.size())
                            journal.reserve(std::max(journal.size()*2,journal.size()+staged.size()));
                        for (std::size_t i=0;i<staged.size();++i)
                            staged[i].sequence=journal_base+journal.size()+1+i;
                        (*accept)(stop,staged);
                    }
                    publish(journal,staged,journal_base);
                    if (control.exchanged) ++revision;
                };
                if (target==begin) {
                    finish(begin);
                    break;
                }
                const auto until=std::min({target,p.interval.stop,begin+spec.window_s});
                require(until>begin,"Requested window is below clock resolution");
                // Torque and point loads depend on time, mass and attitude only.
                // IAS15 can sample a body-fixed force on the same trajectory
                // at any trial epoch. Only the accepted prefix commits.
                const auto rotate=[&](double end) {
                    return p.rotation.advance(begin,end,p.interval,p.layout.bodies);
                };
                const bool local=p.interval.body_forces;
                auto angular=local ? rotate(until) : detail::RotationWindow{};
                auto grid=p.kernel->advance(until,local ? &angular : nullptr,!orbit_only);
                const double stop=p.kernel->time_s();
                if (!local) angular=rotate(stop);
                else if (stop<until) angular.truncate(stop);
                if (orbit_only) overlaps.clear();
                else sweep(begin,stop,std::move(grid),overlaps,staged,angular);
                if (stop==p.interval.stop) {
                    auto next=p.at(p.schedule,stop);
                    apply_boundary(p,p.schedule,stop,0,staged);
                    p.kernel->configure(next.rows,true);
                    finish(stop);
                    p.interval=std::move(next);
                } else finish(stop);
                touching.swap(overlaps);
                p.rotation.commit(std::move(angular));
                p.kernel->commit();
                if (accept || single) break;
            } catch (...) {
                if (control.exchanged) control.exchange(p);
                restore();
                throw;
            }
        }
        return {p.kernel->time_s(),p.kernel->time_s()==limit,journal_base+journal.size()};
    }
};

World::World(WorldSpec spec, std::vector<BodySpec> bodies) {
    Checkpoint::Data d;
    d.time=d.tick_epoch=spec.initial_time_s;
    d.spec=std::move(spec);
    d.dynamic=std::move(bodies);
    impl_=std::make_unique<Impl>(d);
}

World::World(std::unique_ptr<Impl> impl):impl_(std::move(impl)) {}
World::~World()=default;
World::World(World&&) noexcept=default;
World& World::operator=(World&&) noexcept=default;
double World::time_s() const { return impl_->active().kernel->time_s(); }
std::vector<BodySpec> World::specification() const { return impl_->active().layout.bodies; }
bool World::contacts_enabled() const { return impl_->spec.contacts; }
std::uint64_t World::revision() const { return impl_->revision; }

Handle World::handle(const std::string& key) const {
    require(impl_->active().layout.slots.count(key),"Unknown object");
    return {impl_->id,key,impl_->generation.at(key)};
}

bool World::fixed_mass(const std::string& key) const {
    const auto& layout=impl_->active().layout;
    const auto index=layout.slots.at(key);
    return index<layout.rails || layout.bodies[index].gravity_mass_kg>0.;
}

std::vector<Handle> World::spawn_many(const std::vector<BodySpec>& bodies) {
    if (bodies.empty()) return {};
    return impl_->edit(bodies,{});
}

void World::remove_many(const std::vector<Handle>& bodies) {
    if (bodies.empty()) return;
    const auto& layout=impl_->active().layout;
    std::set<std::string> ids;
    for (const auto& h:bodies) {
        auto current=handle(h.id);
        require(current.world==h.world && current.generation==h.generation &&
                ids.insert(h.id).second,"Stale, foreign or duplicate handle");
        require(layout.slots.at(h.id)>=layout.rails,"Cannot remove Rail background");
    }
    impl_->edit({},ids);
}

void World::schedule_many(const std::vector<Input>& inputs) {
    if (inputs.empty()) return;
    auto merged=impl_->active().schedule.commands;
    const auto offset=merged.size();
    merged.insert(merged.end(),inputs.begin(),inputs.end());
    impl_->update(std::move(merged),offset,time_s());
}

void World::replace_at(const std::string& id, double at, const std::vector<Input>& inputs) {
    replace_channel_at(handle(id),{},at,inputs);
}

void World::replace_channel_at(const Handle& h,const Channel& key,double at,std::vector<Input> inputs) {
    const auto& id=h.id;
    const auto current=handle(id);
    require(h.world==current.world && h.generation==current.generation,"Stale or foreign handle");
    require(key.source.empty()==key.name.empty(),"Incomplete control channel");
    auto& p=impl_->active();
    require(std::isfinite(at) && at>time_s() && p.layout.slots.count(id) &&
            p.layout.slots.at(id)>=p.layout.rails,"Expected a future boundary and a dynamic body");
    if (impl_->spec.mode==Mode::Rail) require(at<=p.kernel->rail_end(),"Boundary beyond Rail");
    auto next=p.schedule.trim(id,at,key);
    const auto offset=next.size();
    for (auto& cmd:inputs) {
        require(detail::target(cmd)==id,"Replacement has a different target");
        std::visit([&](auto& row){ row.channel=key; },cmd);
        next.push_back(std::move(cmd));
    }
    impl_->update(std::move(next),offset,at);
}

void World::cancel_at(const std::string& id, double at) { replace_at(id,at,{}); }
void World::cancel_channel_at(const Handle& h,const Channel& key,double at) {
    replace_channel_at(h,key,at,{});
}

Progress World::advance_to(double target) { return impl_->advance(target); }

// Stop after one complete accepted IAS15 window. A short window (an input
// boundary, coverage, or the trajectory memory cap) must never overwrite an
// unsampled epoch. An exact endpoint observes any already committed impulse.
bool World::sample_window(double epoch,double limit,std::vector<Row>& rows,std::vector<double>& masses) {
    require(std::isfinite(epoch) && std::isfinite(limit) && epoch<=limit &&
            limit<=coverage_end() && !contacts_enabled(),"Invalid display interval");
    auto& p=impl_->active();
    if (epoch>time_s()) {
        impl_->advance(limit,nullptr,{},{},true);
        if (epoch>time_s()) return false;
    }
    if (epoch==time_s()) {
        rows=p.kernel->state();
        masses=p.interval.masses({epoch});
    } else {
        rows=p.kernel->sample({epoch});
        // The current interval may already be to the right of a mass jump.
        // Resolve old mass laws against the schedule, not the new balance.
        if (p.schedule.commands.empty()) masses=p.interval.fixed;
        else masses=p.at(p.schedule,epoch).masses({epoch});
    }
    return true;
}
double World::coverage_end() const { return impl_->active().kernel->rail_end(); }
Progress World::control_window(double until,const std::vector<std::string>& renew,
                               const std::vector<Input>& inputs,const Impl::Accept& accept,bool orbit_only) {
    return impl_->advance(until,&accept,renew,inputs,false,orbit_only);
}

Progress World::step_ticks(std::uint64_t count) {
    require(count>0 && count<=10'000'000,"Invalid tick count");
    const auto now=time_s();
    if (now!=impl_->tick_epoch+impl_->ticks/20.) {
        impl_->tick_epoch=now;
        impl_->ticks=0;
    }
    Progress result;
    for (std::uint64_t i=0;i<count;++i) {
        const auto next=impl_->tick_epoch+(impl_->ticks+1)/20.;
        require(next>time_s(),"Tick below clock resolution");
        result=impl_->advance(next);
        if (result.time_s==next) ++impl_->ticks;
        if (result.coverage_end) break;
    }
    return result;
}

State World::state() const {
    const auto& p=impl_->active();
    State s;
    s.time_s=time_s();
    s.revision=revision();
    s.ids.reserve(p.layout.bodies.size());
    s.rotational.reserve(p.layout.bodies.size());
    for (const auto& body:p.layout.bodies) {
        s.ids.push_back(body.id);
        s.rotational.push_back(body.inertia_kg_m2.has_value());
    }
    s.rows=p.kernel->state();
    s.mass_kg=p.interval.masses({s.time_s});
    p.layout.geometry.properties(s,&p.rotation);
    return s;
}

std::vector<std::vector<Row>> World::sample(const std::vector<double>& times) const {
    const auto& p=impl_->active();
    const auto n=p.layout.bodies.size();
    require(times.size()<=max_rows/std::max<std::size_t>(n,1),"Sample budget exceeded");
    return p.kernel->sample_epochs(times);
}

std::vector<Row> World::sample_ranges(const std::vector<SampleRange>& requests) const {
    const auto& p=impl_->active();
    const auto width=p.layout.bodies.size();
    std::size_t count=0;
    for (const auto& request:requests) {
        require(request.count && request.first<width && request.count<=width-request.first,
                "Invalid sample range");
        require(request.count<=max_rows-count,"Sample budget exceeded");
        count+=request.count;
    }
    return p.kernel->sample_ranges(requests,count);
}

std::vector<Event> World::events(std::uint64_t after, const std::string& kind) const {
    const auto& log=impl_->journal;
    require(after>=impl_->journal_base && after-impl_->journal_base<=log.size(),"Event cursor outside history");
    after-=impl_->journal_base;
    std::vector<Event> result;
    for (auto it=log.begin()+after;it!=log.end();++it)
        if (kind.empty() || it->kind==kind) result.push_back(*it);
    return result;
}

void World::discard_events_through(std::uint64_t sequence) {
    auto& log=impl_->journal;
    require(sequence>=impl_->journal_base && sequence-impl_->journal_base<=log.size(),"Invalid journal cutoff");
    log.erase(log.begin(),log.begin()+(sequence-impl_->journal_base));
    impl_->journal_base=sequence;
}

Checkpoint World::checkpoint() const {
    const auto& p=impl_->active();
    auto d=std::make_shared<Checkpoint::Data>();
    d->spec=impl_->spec;
    d->query=impl_->query;
    d->dynamic=p.layout.dynamics();
    d->inputs=p.schedule.commands;
    d->simulation=p.kernel->save();
    d->generation=impl_->generation;
    d->touching=impl_->touching;
    d->rotation=p.rotation;
    d->time=time_s();
    d->ticks=impl_->ticks;
    d->tick_epoch=impl_->tick_epoch;
    d->revision=revision();
    Checkpoint point;
    point.data_=std::move(d);
    return point;
}

World World::fork(const Checkpoint& point) {
    require(bool(point.data_),"Empty checkpoint");
    return World(std::make_unique<Impl>(*point.data_));
}
World World::forecast(const Checkpoint& point,const ContactQuery& query) {
    require(bool(point.data_),"Empty checkpoint");
    return World(std::make_unique<Impl>(*point.data_,&query));
}
} // namespace orbit
