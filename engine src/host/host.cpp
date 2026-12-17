#include <orbit/host.hpp>
#include "loader.hpp"

#include <algorithm>
#include <cmath>
#include <cstring>
#include <limits>
#include <set>
#include <stdexcept>
#include <tuple>
#include <unordered_map>
#include <utility>

namespace orbit {
namespace {
using host_detail::Plugin;
using Bytes=std::vector<uint8_t>;
void require(bool ok,const char* message) {
    if (!ok) throw std::invalid_argument(message);
}
bool has(const std::vector<std::string>& names,const std::string& name) {
    return std::find(names.begin(),names.end(),name)!=names.end();
}
struct Clock {
    double origin{};
    double next{};
    std::uint64_t tick{};
    double scheduled_until{};
    void restart(double now) { origin=next=now; tick=0; }
    void advance(double now,double period) {
        // Match the engine's integer tick grid for reciprocal integer rates.
        const auto hz=std::round(1./period);
        ++tick;
        next=origin+(std::isfinite(hz) && hz>0 && 1./hz==period ? tick/hz : tick*period);
        if (!(std::isfinite(next) && next>now)) throw std::runtime_error("Control period below clock resolution");
    }
};
struct Image {
    Plugin package;
    Clock clock;
    Bytes state;
};

class Instance {
    // The instance must die before the dlopen reference. Never assign
    // across instances: erasing a module moves only unique_ptrs to these.
    std::unique_ptr<void,void(*)(void*)> object;
public:
    Plugin package;
    Clock clock;
    Bytes accepted; // last verified recovery image, never a speculative view
    explicit Instance(const Plugin& p,double now)
        : object(nullptr,p.api().destroy),package(p),clock{now,now,0} {
        object.reset(package.api().create());
        if (!object) throw std::runtime_error("Unable to create mod "+p.id);
    }
    ~Instance() { object.reset(); }
    void* self() const { return object.get(); }
    const OrbitModApi& api() const { return package.api(); }
    Bytes save() const {
        uint32_t n=0;
        if (api().save(self(),nullptr,0,&n)!=ORBIT_MOD_OK || n>ORBIT_MOD_MAX_STATE_BYTES)
            throw std::runtime_error("Invalid state size from "+package.id);
        Bytes bytes(n);
        if (n && (api().save(self(),bytes.data(),n,&n)!=ORBIT_MOD_OK || n!=bytes.size()))
            throw std::runtime_error("Failed to save "+package.id);
        return bytes;
    }
    void restore(const Bytes& bytes) {
        if (api().restore(self(),bytes.data(),static_cast<uint32_t>(bytes.size()))!=ORBIT_MOD_OK)
            throw std::runtime_error("Failed to restore "+package.id);
    }
};

using Ratings=std::unordered_map<std::string,RotationLimits>;
struct View {
    State state;
    std::vector<OrbitModBody> bodies;
    std::vector<OrbitModRotation> rotations;
    const Ratings& ratings;
    View(const World& world,const Ratings& limits):state(world.state()),bodies(state.ids.size()),ratings(limits) {
        for (std::size_t i=0;i<bodies.size();++i) {
            auto& row=bodies[i];
            row.id=state.ids[i].c_str();
            row.generation=world.handle(row.id).generation;
            row.mass_kg=state.mass_kg[i];
            row.rotational=state.rotational[i];
            row.fixed_mass=world.fixed_mass(row.id);
            std::copy_n(state.rows[i].begin(),6,row.row);
            std::copy_n(state.orientations_xyzw[i].begin(),4,row.orientation_xyzw);
            std::copy_n(state.angular_velocity_rad_s[i].begin(),3,row.angular_velocity_rad_s);
        }
    }
    OrbitModRotationView slice(const Plugin& plugin,double next,uint64_t revision) {
        const bool read=has(plugin.capabilities,"world.read");
        const bool extended=read && has(plugin.services,"state.rotation.v1");
        if (extended && rotations.empty()) {
            rotations.resize(bodies.size());
            for (std::size_t i=0;i<bodies.size();++i) {
                auto& row=rotations[i];
                std::copy_n(state.inertia_kg_m2[i].begin(),6,row.inertia_kg_m2);
                const auto it=ratings.find(state.ids[i]);
                if (it==ratings.end()) continue;
                const auto& r=it->second;
                std::copy_n(r.max_torque_nm.begin(),3,row.max_torque_nm);
                std::copy_n(r.max_rate_rad_s.begin(),3,row.max_rate_rad_s);
                row.delay_s=r.delay_s;
            }
        }
        return {{state.time_s,next,read ? bodies.data() : nullptr,
                read ? static_cast<uint32_t>(bodies.size()) : 0u,revision},extended ? rotations.data() : nullptr};
    }
};

class Writer {
    const World& world;
    const Plugin& plugin;
    const OrbitModView& view;
    std::vector<Input>& out;
    std::set<std::pair<std::string,std::string>> channels;
    bool failed=false;
    void emit(const OrbitModInput& r) {
        require(out.size()<65536 && r.body_id && r.channel && *r.channel && std::strlen(r.channel)<=96,
                "Invalid mod channel or output budget");
        const auto handle=world.handle(r.body_id);
        require(handle.generation==r.generation,"Stale mod control");
        require(r.start_s>=view.time_s && r.start_s<view.next_s && r.end_s<=view.next_s &&
                std::isfinite(r.end_s),"Control outside granted window");
        Channel key{plugin.id,r.channel};
        require(key.name.find_first_not_of("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.-")==std::string::npos
                && channels.emplace(handle.id,key.name).second,"Invalid or duplicate channel");
        const Vec3 value{r.vector[0],r.vector[1],r.vector[2]};
        const Polynomial p{r.mass_kg[0],r.mass_kg[1],r.mass_kg[2]};
        require(r.has_mass==0 || (r.has_mass==1 && has(plugin.capabilities,"mass.write")),
                "Unauthorized mass update");
        if (r.kind==ORBIT_MOD_FORCE) {
            require(has(plugin.capabilities,"force.add") && r.end_s>r.start_s,"Invalid force");
            Force f;
            f.body_id=handle.id;
            f.channel=key;
            f.start_s=r.start_s;
            f.vector=value;
            f.duration_s=r.end_s-r.start_s;
            f.cutoff_s=r.end_s;
            if (r.has_mass) f.mass_kg=p;
            out.emplace_back(std::move(f));
        } else if (r.kind==ORBIT_MOD_TORQUE) {
            require(has(plugin.capabilities,"torque.add") && r.end_s>r.start_s && !r.has_mass,
                    "Invalid torque");
            Torque tau;
            tau.body_id=handle.id;
            tau.start_s=r.start_s;
            tau.duration_s=r.end_s-r.start_s;
            tau.vector=value;
            tau.body_frame=true;
            tau.cutoff_s=r.end_s;
            tau.channel=key;
            out.emplace_back(std::move(tau));
        } else {
            require(r.kind==ORBIT_MOD_IMPULSE && r.start_s==r.end_s &&
                    has(plugin.capabilities,"impulse.add"),"Invalid velocity jump");
            out.emplace_back(Impulse{handle.id,r.start_s,value,
                             r.has_mass ? std::optional<double>(p[0]) : std::nullopt,key});
        }
    }
    static int32_t write(void* context,const OrbitModInput* row) noexcept {
        auto& writer=*static_cast<Writer*>(context);
        try {
            if (!row || writer.failed) throw std::invalid_argument("Invalid output");
            writer.emit(*row);
            return ORBIT_MOD_OK;
        } catch (...) {
            writer.failed=true;
            return ORBIT_MOD_INVALID;
        }
    }
public:
    Writer(const World& w,const Plugin& p,const OrbitModView& v,std::vector<Input>& out)
        :world(w),plugin(p),view(v),out(out) {}
    void run(const Instance& instance) {
        const OrbitModWriter sink{this,write};
        if (instance.api().on_control(instance.self(),&view,&sink)!=ORBIT_MOD_OK || failed)
            throw std::runtime_error("Rejected control batch from "+plugin.id);
    }
};

struct Receipt {
    std::vector<OrbitModEvent> events;
    std::vector<std::vector<const char*>> names;
    void append(const std::vector<Event>& input, uint64_t& sequence) {
        for (const auto& e:input) {
            auto& ids=names.emplace_back();
            for (const auto& name:e.bodies) ids.push_back(name.c_str());
            // Forked worlds start a fresh public journal, but mod cursors
            // continue from the checkpoint even with an undelivered prefix.
            events.push_back({++sequence,e.time_s,e.kind.c_str(),ids.data(),static_cast<uint32_t>(ids.size())});
        }
    }
    void deliver(Instance& m,double time) const {
        const OrbitModReceipt receipt{time,events.data(),static_cast<uint32_t>(events.size())};
        if (m.api().after_commit(m.self(),&receipt)!=ORBIT_MOD_OK)
            throw std::runtime_error("Failed mod receipt: "+m.package.id);
    }
};
} // namespace

struct HostCheckpoint::Data {
    Checkpoint physics;
    Ratings ratings;
    bool passive=false;
    std::vector<Image> images;
    std::vector<Event> pending;
    uint64_t revision{},ticks{},receipt_sequence{};
    double epoch{};
};

struct Host::Impl {
    World world;
    Ratings ratings;
    std::vector<std::unique_ptr<Instance>> instances;
    uint64_t revision=0, cursor=0, ticks=0, receipt_sequence=0;
    double epoch{};
    bool loaded=false, faulted=false;
    std::vector<Event> inherited;

    explicit Impl(World initial):world(std::move(initial)),epoch(world.time_s()) {}

    void healthy() const {
        if (faulted) throw std::runtime_error("Unrecoverable plugin state, restore a checkpoint");
    }

    Instance& find(const std::string& id) const {
        for (const auto& m:instances) if (m->package.id==id) return *m;
        throw std::invalid_argument("No such active mod: "+id);
    }

    void revert(Instance& m,const Bytes& before) {
        try { m.restore(before); }
        catch (...) { faulted=true; throw; }
    }

    enum class WindowMode { Control, Coast, Revoke, Disable };
    Progress window(double target,WindowMode mode=WindowMode::Control,Instance* owner=nullptr,bool orbit_only=false) {
        const auto now=world.time_s();
        std::vector<Bytes> next_image(instances.size());
        auto sequence=receipt_sequence;
        std::vector<Clock> clocks;
        std::vector<std::string> renew;
        std::vector<Input> inputs;
        std::optional<View> shared;
        bool delivered=false;
        std::vector<Event> queued=world.events(cursor);
        for (const auto& mod:instances) {
            clocks.push_back(mod->clock);
        }
        try {
            for (std::size_t i=0;i<instances.size();++i) {
                const auto& m=*instances[i];
                if (mode!=WindowMode::Control) {
                    if (&m==owner) {
                        renew.push_back(m.package.id);
                        clocks[i].scheduled_until=now;
                    }
                    continue;
                }
                auto& clock=clocks[i];
                if (clock.next<=now) {
                    if (!shared) shared.emplace(world,ratings);
                    clock.advance(now,m.package.period_s);
                    clock.next=std::min(clock.next,world.coverage_end());
                    const auto view=shared->slice(m.package,clock.next,revision);
                    const auto before=inputs.size();
                    Writer(world,m.package,view.base,inputs).run(m);
                    clock.scheduled_until=inputs.size()>before?clock.next:now;
                    renew.push_back(m.package.id);
                }
                target=std::min(target,clock.next);
            }
            // Plugin changes remain private until Jolt and all receipts
            // succeed. World commits exactly one window or rolls it back.
            auto result=world.control_window(target,renew,inputs,[&](double time,const std::vector<Event>& events) {
                // Passive controllers do not need empty control ticks. Real
                // events (including the checkpoint prefix) are still delivered
                // transactionally before the external reader can discard them.
                if (mode==WindowMode::Coast && inherited.empty() && queued.empty() && events.empty()) return;
                delivered=true;
                Receipt receipt;
                receipt.append(inherited,sequence);
                receipt.append(queued,sequence);
                receipt.append(events,sequence);
                for (std::size_t i=0;i<instances.size();++i) {
                    const auto& m=instances[i];
                    if (mode==WindowMode::Disable && m.get()==owner) continue;
                    receipt.deliver(*m,time);
                    // Reject an oversized or unreadable state before committing
                    // any participant's clock, physics or event stream.
                    next_image[i]=m->save();
                }
            },orbit_only);
            cursor=result.last_sequence;
            receipt_sequence=sequence;
            inherited.clear();
            for (std::size_t i=0;i<instances.size();++i) {
                if (mode==WindowMode::Coast) clocks[i].restart(result.time_s);
                instances[i]->clock=clocks[i];
                if (delivered) instances[i]->accepted.swap(next_image[i]);
            }
            return result;
        } catch (...) {
            for (const auto& m:instances) revert(*m,m->accepted);
            throw;
        }
    }
};

Host::Host(WorldSpec spec,std::vector<BodySpec> bodies)
    : impl_(std::make_unique<Impl>(World(std::move(spec),std::move(bodies)))) {}
Host::Host(std::unique_ptr<Impl> p):impl_(std::move(p)) {}
Host::~Host()=default;
Host::Host(Host&&) noexcept=default;
Host& Host::operator=(Host&&) noexcept=default;

void Host::load(const std::vector<std::filesystem::path>& paths) {
    impl_->healthy();
    require(!impl_->loaded && paths.size()<=64,"Select at most 64 packages once at startup");
    auto packages=host_detail::load_packages(paths);
    std::vector<std::unique_ptr<Instance>> staged;
    for (const auto& p:packages) {
        staged.push_back(std::make_unique<Instance>(p,time_s()));
        staged.back()->accepted=staged.back()->save();
    }
    impl_->instances=std::move(staged);
    impl_->loaded=true;
    if (!paths.empty()) ++impl_->revision;
}

std::vector<ControllerInfo> Host::controllers() const {
    std::vector<ControllerInfo> result;
    result.reserve(impl_->instances.size());
    for (const auto& m:impl_->instances) result.push_back(m->package);
    return result;
}

std::vector<std::string> Host::mods() const {
    std::vector<std::string> result;
    for (const auto& instance:impl_->instances) result.push_back(instance->package.id);
    return result;
}

std::vector<std::string> Host::commands() const {
    std::vector<std::string> result;
    for (const auto& instance:impl_->instances) {
        const auto& commands=instance->package.commands;
        result.insert(result.end(),commands.begin(),commands.end());
    }
    return result;
}

void Host::disable(const std::string& id) {
    impl_->healthy();
    auto& m=impl_->find(id);
    auto& all=impl_->instances;
    for (const auto& dep:all)
        require(!has(dep->package.dependencies,id),"Disable dependent mods first");
    impl_->window(time_s(),Impl::WindowMode::Disable,&m);
    all.erase(std::find_if(all.begin(),all.end(),[&](auto& ptr){return ptr.get()==&m;}));
    ++impl_->revision;
}

std::vector<double> Host::command(const std::string& id,const std::string& verb,
                                  const Handle& h,const std::vector<double>& args) {
    impl_->healthy();
    auto& m=impl_->find(id);
    const auto current=handle(h.id);
    require(h.world==current.world && h.generation==current.generation,"Stale or foreign handle");
    require(has(m.package.commands,id+"."+verb),"Unregistered mod command");
    require(args.size()<=256 && std::all_of(args.begin(),args.end(),[](double x){return std::isfinite(x);}),
            "Invalid command parameters");
    View state(impl_->world,impl_->ratings);
    const auto view=state.slice(m.package,m.clock.next,revision());
    const OrbitModCommand request{verb.c_str(),h.id.c_str(),h.generation,args.data(),
                                  static_cast<uint32_t>(args.size()),&view.base};
    std::array<double,256> buf{};
    OrbitModResult output{buf.data(),static_cast<uint32_t>(buf.size()),0};
    try {
        require(m.api().command(m.self(),&request,&output)==ORBIT_MOD_OK,"Mod rejected request");
        require(output.count<=buf.size() && output.values==buf.data() &&
                std::all_of(buf.begin(),buf.begin()+output.count,[](double x){return std::isfinite(x);}),
                "Invalid mod response");
        auto values=std::vector<double>(buf.begin(),buf.begin()+output.count);
        auto image=m.save();
        if (verb=="status") require(image==m.accepted,"Status changed mod state");
        const bool changed=verb!="status" && verb!="preview";
        if (changed && m.clock.scheduled_until>time_s() && m.package.passive && m.package.passive(m.self())) {
            // Closing the last active setpoint revokes its pending output
            // at the current time. Keep the pre-command image until accepted.
            impl_->window(time_s(),Impl::WindowMode::Revoke,&m);
        } else {
            m.accepted.swap(image);
        }
        if (changed) {
            m.clock.restart(time_s());
            ++impl_->revision;
        }
        return values;
    } catch (...) {
        impl_->revert(m,m.accepted);
        throw;
    }
}

Handle Host::handle(const std::string& id) const { return impl_->world.handle(id); }
bool Host::fixed_mass(const std::string& id) const { return impl_->world.fixed_mass(id); }

std::vector<Handle> Host::spawn_many(const std::vector<BodySpec>& bodies) {
    impl_->healthy();
    auto out=impl_->world.spawn_many(bodies);
    if (!bodies.empty()) ++impl_->revision;
    return out;
}

void Host::remove_many(const std::vector<Handle>& bodies) {
    impl_->healthy();
    impl_->world.remove_many(bodies);
    for (const auto& h:bodies) impl_->ratings.erase(h.id);
    if (!bodies.empty()) ++impl_->revision;
}

void Host::set_rotation_limits(const Handle& h,const RotationLimits& limits) {
    impl_->healthy();
    const auto current=handle(h.id);
    require(h.world==current.world && h.generation==current.generation,"Stale or foreign handle");
    for (const auto& axes:{limits.max_torque_nm,limits.max_rate_rad_s})
        for (double x:axes) require(x>=0 && std::isfinite(x),"Invalid rotation limit");
    require(limits.delay_s>=0 && std::isfinite(limits.delay_s),"Invalid response delay");
    impl_->ratings.insert_or_assign(h.id,limits);
    ++impl_->revision;
}

Progress Host::advance_to(double target) {
    impl_->healthy();
    require(std::isfinite(target) && target>=time_s(),"Invalid host target time");
    if (impl_->instances.empty()) return impl_->world.advance_to(target);
    target=std::min(target,impl_->world.coverage_end());
    if (target==time_s()) return impl_->world.advance_to(target);
    Progress progress;
    while (time_s()<target) progress=impl_->window(target);
    return progress;
}

Progress Host::step_ticks(std::uint64_t count) {
    impl_->healthy();
    require(count && count<=10000000,"Invalid tick count");
    if (impl_->instances.empty()) return impl_->world.step_ticks(count);
    if (time_s()!=impl_->epoch+impl_->ticks/20.) {
        impl_->epoch=time_s();
        impl_->ticks=0;
    }
    Progress result;
    for (std::uint64_t i=0;i<count;++i) {
        const auto end=impl_->epoch+(impl_->ticks+1)/20.;
        require(end>time_s(),"Insufficient clock precision");
        result=advance_to(end);
        if (result.time_s==end) ++impl_->ticks;
        if (result.coverage_end) break;
    }
    return result;
}

double Host::time_s() const { return impl_->world.time_s(); }
std::uint64_t Host::revision() const { return impl_->revision; }
State Host::state() const {
    State state=impl_->world.state();
    state.revision=revision();
    return state;
}
std::vector<Event> Host::events(std::uint64_t after,const std::string& kind) const {
    return impl_->world.events(after,kind);
}

void Host::discard_events_through(std::uint64_t sequence) {
    if (!impl_->instances.empty()) sequence=std::min(sequence,impl_->cursor);
    impl_->world.discard_events_through(sequence);
    if (impl_->instances.empty()) impl_->cursor=sequence;
}

HostCheckpoint Host::checkpoint() const {
    impl_->healthy();
    auto point=std::make_shared<HostCheckpoint::Data>();
    point->physics=impl_->world.checkpoint();
    point->ratings=impl_->ratings;
    point->passive=passive();
    point->revision=revision();
    point->receipt_sequence=impl_->receipt_sequence;
    point->ticks=impl_->ticks;
    point->epoch=impl_->epoch;
    point->pending=impl_->inherited;
    const auto pending=impl_->world.events(impl_->cursor);
    point->pending.insert(point->pending.end(),pending.begin(),pending.end());
    for (const auto& m:impl_->instances) point->images.push_back({m->package,m->clock,m->accepted});
    HostCheckpoint result;
    result.data_=std::move(point);
    return result;
}

Host Host::fork(const HostCheckpoint& checkpoint) {
    require(bool(checkpoint.data_),"Empty host checkpoint");
    return restore(checkpoint,World::fork(checkpoint.data_->physics));
}
Host Host::restore(const HostCheckpoint& checkpoint,World world) {
    const auto& point=*checkpoint.data_;
    auto p=std::make_unique<Impl>(std::move(world));
    p->ratings=point.ratings;
    p->epoch=point.epoch;
    p->ticks=point.ticks;
    // A speculative branch inherits confirmed behavior, never the authority
    // to commit a proposal previewed against its parent's world revision.
    p->revision=point.revision+1;
    p->receipt_sequence=point.receipt_sequence;
    p->loaded=true;
    p->inherited=point.pending;
    for (const auto& image:point.images) {
        // The immutable library identity and code stay pinned by the image.
        auto m=std::make_unique<Instance>(image.package,p->world.time_s());
        m->clock=image.clock;
        m->restore(image.state);
        m->accepted=image.state;
        p->instances.push_back(std::move(m));
    }
    return Host(std::move(p));
}
bool Host::passive() const {
    impl_->healthy();
    for (const auto& m:impl_->instances)
        if (m->clock.scheduled_until>time_s() || !m->package.passive ||
            !m->package.passive(m->self())) return false;
    return true;
}
bool Host::contacts_enabled() const { return impl_->world.contacts_enabled(); }
std::vector<BodySpec> Host::specification() const { return impl_->world.specification(); }
Host Host::fork_forecast(const HostCheckpoint& point) {
    require(bool(point.data_),"Empty forecast checkpoint");
    return forecast(point,World::fork(point.data_->physics));
}
Host Host::fork_forecast(const HostCheckpoint& point,const ContactQuery& query) {
    require(bool(point.data_),"Empty forecast checkpoint");
    return forecast(point,World::forecast(point.data_->physics,query));
}
Host Host::forecast(const HostCheckpoint& point,World world) {
    if (!point.data_->passive) return restore(point,std::move(world));
    auto p=std::make_unique<Impl>(std::move(world));
    p->ratings=point.data_->ratings;
    p->loaded=true;
    p->revision=point.data_->revision+1;
    return Host(std::move(p));
}
bool Host::sample_window(double epoch,double limit,std::vector<Row>& rows,std::vector<double>& masses) {
    impl_->healthy();
    require(impl_->instances.empty(),"Cannot skip active controllers for a display query");
    return impl_->world.sample_window(epoch,limit,rows,masses);
}
Progress Host::coast_to(double target) {
    return coast(target,false);
}
Progress Host::coast_orbit_to(double target) {
    return coast(target,true);
}
Progress Host::coast(double target,bool orbit_only) {
    impl_->healthy();
    require(std::isfinite(target) && target>=time_s(),"Invalid host target time");
    target=std::min(target,impl_->world.coverage_end());
    if ((!orbit_only && impl_->instances.empty()) || target==time_s()) return impl_->world.advance_to(target);
    Progress result;
    while (time_s()<target) {
        result=impl_->window(target,passive()?Impl::WindowMode::Coast:Impl::WindowMode::Control,nullptr,orbit_only);
    }
    return result;
}
void Host::schedule_many(const Channel& key,std::vector<Input> inputs) {
    impl_->healthy();
    require(!key.source.empty() && !key.name.empty(),"Expected an owned input channel");
    for (const auto& m:impl_->instances)
        require(m->package.id!=key.source,"Controller source is reserved");
    if (inputs.empty()) return;
    for (auto& cmd:inputs)
        std::visit([&](auto& row){row.channel=key;},cmd);
    impl_->world.schedule_many(inputs);
    ++impl_->revision;
}
void Host::replace_channel_at(const Handle& h,const Channel& key,double at,std::vector<Input> inputs) {
    impl_->healthy();
    require(!key.source.empty() && !key.name.empty(),"Expected an owned input channel");
    for (const auto& m:impl_->instances)
        require(m->package.id!=key.source,"Controller source is reserved");
    impl_->world.replace_channel_at(h,key,at,std::move(inputs));
    ++impl_->revision;
}
} // namespace orbit
