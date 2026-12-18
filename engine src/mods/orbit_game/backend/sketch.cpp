#include "sketch.hpp"

#include <algorithm>
#include <chrono>
#include <cmath>
#include <condition_variable>
#include <mutex>
#include <stdexcept>
#include <thread>

namespace orbit_game {
namespace {
using namespace orbit;
using Clock=std::chrono::steady_clock;

void check(bool valid) {
    if (!valid) throw std::invalid_argument("Invalid maneuver sketch");
}

std::size_t slot(const std::vector<std::string>& ids,const std::string& id) {
    const auto it=std::find(ids.begin(),ids.end(),id);
    check(it!=ids.end());
    return static_cast<std::size_t>(it-ids.begin());
}

// Capture once per paused physical state, not once per mouse motion. Only the
// submitting thread ever reads live state. The worker owns the private fork.
struct Source {
    const Handle pilot;
    const std::string primary,reference;
    const std::uint64_t revision;
    const double now;
    const bool passive;
    double mass{};
    WorldSpec spec;
    BodySpec ship;
    std::optional<HostCheckpoint> full;

    bool matches(const Host& host) const {
        return revision==host.revision() && now==host.time_s() && pilot.world==host.handle(pilot.id).world;
    }

    Source(const Host& host,const WorldSpec& background,const Craft& craft,const std::string& ref)
        :pilot(craft.body),primary(craft.primary),reference(ref),revision(host.revision()),
         now(host.time_s()),passive(host.passive()),spec(background) {
        const auto state=host.state();
        const auto i=slot(state.ids,pilot.id);
        mass=state.mass_kg.at(i);
        ship=host.specification().at(i);
        check(ship.id==pilot.id && ship.gravity_mass_kg==0. && ship.radius_m>0.);
        std::copy_n(state.rows.at(i).begin(),3,ship.position_m.begin());
        std::copy_n(state.rows.at(i).begin()+3,3,ship.velocity_m_s.begin());
        ship.inertial_mass_kg=mass;
        ship.epoch_s=now;
        ship.orientation_xyzw=state.orientations_xyzw.at(i);
        ship.angular_velocity_rad_s=state.angular_velocity_rad_s.at(i);
        spec.initial_time_s=now;
        spec.gravity_threads=1;
        spec.contacts=false;
    }
};

struct Work {
    std::shared_ptr<const Source> source;
    std::uint64_t serial;
    std::vector<Input> inputs;
    std::set<double> epochs;
    double boundary;
    Forecast::Sampler sampler;
};
} // namespace

struct Sketch::Impl {
    std::shared_ptr<const Source> source;
    std::atomic<std::uint64_t> serial{0};
    std::mutex mutex;
    std::condition_variable wake;
    std::optional<Work> queued;
    SketchResult result;
    bool closing=false;
    std::thread thread;

    ~Impl() {
        {
            std::lock_guard<std::mutex> lock(mutex);
            ++serial;
            closing=true;
        }
        wake.notify_one();
        if (thread.joinable()) thread.join();
    }

    void run() {
        // Only the worker touches this reusable, reduced Rail checkpoint.
        std::weak_ptr<const Source> previous;
        HostCheckpoint reduced;
        for (;;) {
            std::unique_lock<std::mutex> lock(mutex);
            wake.wait(lock,[this]{return closing || queued.has_value();});
            if (closing) return;
            auto work=std::move(*queued);
            queued.reset();
            lock.unlock();
            SketchResult out{work.serial,true,!work.source->full,{}};
            try {
                if (previous.lock()!=work.source) {
                    reduced=out.isolated ? Host(work.source->spec,{work.source->ship}).checkpoint() : HostCheckpoint{};
                    previous=work.source;
                }
                propagate(work,out,work.source->full ? *work.source->full : reduced);
            } catch (...) {
                // A cancelled or unpropagatable drawing never becomes a review.
                out.points.clear();
            }
            lock.lock();
            if (serial==work.serial) result=std::move(out);
        }
    }

    void propagate(const Work& work,SketchResult& out,const HostCheckpoint& point) const {
        const auto& src=*work.source;
        const auto deadline=Clock::now()+std::chrono::milliseconds(1500);
        const auto budget=[&] {check(serial==work.serial && Clock::now()<deadline);};
        budget();
        // Active controllers may consume contact events. Preserve their graph
        // and event stream. Passive display forks can omit collision queries.
        auto world=src.passive ? Host::fork_forecast(point,ContactQuery{}) : Host::fork_forecast(point);
        world.replace_channel_at(world.handle(src.pilot.id),{"orbit_game","maneuver"},work.boundary,work.inputs);
        auto state=world.state();
        const auto pilot=slot(state.ids,src.pilot.id);
        const auto primary=src.primary.empty()?pilot:slot(state.ids,src.primary);
        const auto reference=src.reference.empty()?pilot:slot(state.ids,src.reference);
        out.points.reserve(work.epochs.size());
        for (double epoch:work.epochs) {
            budget();
            if (src.passive && work.sampler) {
                while (!(world.*work.sampler)(epoch,*work.epochs.rbegin(),state.rows,state.mass_kg)) budget();
            } else {
                while (world.time_s()<epoch) {
                    const double next=std::min(epoch,world.time_s()+(src.passive?120.:.25));
                    check(next>world.time_s());
                    world.advance_to(next);
                    check(world.time_s()==next);
                    budget();
                }
                state=world.state();
            }
            out.points.push_back({epoch,state.rows.at(pilot),src.primary.empty()?Row{}:state.rows.at(primary),
                                  src.reference.empty()?Row{}:state.rows.at(reference)});
        }
    }
};

Sketch::Sketch():impl_(std::make_unique<Impl>()) {}
Sketch::~Sketch()=default;

std::uint64_t Sketch::submit(const Host& h,const WorldSpec& spec,const Planner& planner,const Craft& c,
                             const std::string& reference,const std::string& selected,
                             std::vector<Node> nodes,double boundary,double end,Forecast::Sampler sampler) {
    auto& x=*impl_;
    const auto node=std::find_if(nodes.begin(),nodes.end(),[&](const Node& n){return n.id==selected;});
    check(!selected.empty() && node!=nodes.end() && node->duration_s==0.);
    const double start=node->at_s;
    std::set<double> epochs{start,end};
    for (const auto& n:nodes) {
        if (n.at_s>=start) {
            epochs.insert(n.at_s);
            epochs.insert(n.at_s+n.duration_s);
        }
    }
    std::shared_ptr<Source> fresh;
    if (!x.source || x.source->pilot.id!=c.body.id || x.source->pilot.generation!=c.body.generation ||
        x.source->primary!=c.primary || x.source->reference!=reference || !x.source->matches(h))
        fresh=std::make_shared<Source>(h,spec,c,reference);
    const auto& src=fresh ? *fresh : *x.source;
    bool active=false;
    auto inputs=planner.sketch_inputs(c,src.mass,src.now,boundary,end,std::move(nodes),active);
    // A game-owned idle massless pilot cannot perturb any Rail body. Moving
    // references, pending inputs or live controllers require the whole roster.
    if (fresh) {
        if (spec.mode!=Mode::Rail || spec.rail_sha256.empty() || !src.passive || active ||
            (!c.primary.empty() && !h.fixed_mass(c.primary)) || (!reference.empty() && !h.fixed_mass(reference)))
            fresh->full=h.checkpoint();
        x.source=std::move(fresh);
    }
    constexpr int segments=96;
    for (int i=1;i<segments;++i) epochs.insert(start+(end-start)*(double(i)/segments));
    std::lock_guard<std::mutex> lock(x.mutex);
    if (!x.thread.joinable()) x.thread=std::thread([&x]{x.run();});
    const auto serial=++x.serial;
    x.result={serial,false,false,{}};
    x.queued=Work{x.source,serial,std::move(inputs),std::move(epochs),boundary,sampler};
    x.wake.notify_one();
    return serial;
}

SketchResult Sketch::poll(const Host& h,double serial) const {
    auto& x=*impl_;
    check(x.source && serial==double(x.serial) && x.source->matches(h));
    std::lock_guard<std::mutex> lock(x.mutex);
    return x.result;
}

void Sketch::cancel() {
    auto& x=*impl_;
    std::lock_guard<std::mutex> lock(x.mutex);
    ++x.serial;
    x.queued.reset();
    x.result={};
    x.source.reset();
}
} // namespace orbit_game
