#include "plans.hpp"
#include "trajectory_sampling.hpp"

#include <algorithm>
#include <chrono>
#include <condition_variable>
#include <cstring>
#include <deque>
#include <mutex>
#include <stdexcept>
#include <thread>

namespace orbit_game {
namespace {
using namespace orbit;
using Clock=std::chrono::steady_clock;
void require(bool ok,const char* message) {
    if (!ok) throw std::invalid_argument(message);
}

// With no controller consuming receipts a display query needs no contacts.
// Keep every particle and every accepted input, including moving references.
Host display_world(const Host& live) {
    const auto point=live.checkpoint();
    return live.passive() ? Host::fork_forecast(point,ContactQuery{}) : Host::fork_forecast(point);
}

struct AngularRate {
    double speed2{},radius2{};
    bool unresolved(double dt) const {
        return radius2>0. && dt*dt*speed2>4.*radius2;
    }
};
AngularRate relative_rate(const Row& a,const Row& b) {
    AngularRate rate;
    for (std::size_t k=0;k<3;++k) {
        const double r=a[k]-b[k],v=a[k+3]-b[k+3];
        rate.radius2+=r*r;
        rate.speed2+=v*v;
    }
    return rate;
}
} // namespace

struct Forecast::Impl {
    const Craft craft;
    const std::uint64_t revision;
    const double begin,end;
    double slice;
    std::size_t intervals,index=0,primary=0;
    std::vector<BodySpec> bodies;
    std::vector<std::size_t> slots,parents;
    std::vector<std::string> ids;
    std::vector<AngularRate> rates;
    double previous=0.,sampled=0.;
    Sampler dense=nullptr;
    std::set<double> boundaries;
    std::optional<TrajectorySampling> spacing;
    std::size_t extra{};
    double next_sample=std::numeric_limits<double>::infinity();
    Host world;

    Impl(const Host& h,const Craft& c,double seconds,std::size_t n,const std::vector<Node>& scheduled,bool adaptive,Sampler sampler)
        : craft(c),revision(h.revision()),begin(h.time_s()),end(begin+seconds),slice(h.passive()?120.:.25),
          intervals(n),bodies(h.specification()),world(display_world(h)) {
        require(n>0 && std::isfinite(end) && begin+seconds/n>begin,"Unrepresentable forecast sampling interval");
        sampled=begin;
        if (h.passive() && sampler && bodies.size()>=128) dense=sampler;
        const auto locate=[&](const std::string& id) {
            const auto it=std::find_if(bodies.begin(),bodies.end(),[&](const auto& b){return b.id==id;});
            require(it!=bodies.end(),"Missing forecast body");
            return static_cast<std::size_t>(it-bodies.begin());
        };
        const auto pilot=locate(c.body.id);
        primary=c.primary.empty()?pilot:locate(c.primary);
        const std::set<std::string> watched(c.watched.begin(),c.watched.end());
        for (std::size_t i=0;i<bodies.size();++i)
            if (i!=pilot && (c.watch_all || i==primary || bodies[i].gravity_mass_kg>0. || watched.count(bodies[i].id)))
                slots.push_back(i);
        if (adaptive) {
            spacing.emplace(bodies,pilot,slots);
            extra=std::min<std::size_t>(8192,500000/(slots.size()+1));
        }
        slots.insert(slots.begin(),pilot);
        for (auto i:slots) ids.push_back(bodies[i].id);
        parents=slots;
        rates.resize(slots.size());
        for (const auto& node:scheduled)
            for (double time:{node.at_s,node.at_s+node.duration_s})
                if (time>begin && time<end) boundaries.insert(time);
    }

    // A single sampling clock for both legacy JSON and packed delivery.
    bool sample(State& state,Clock::time_point deadline,const std::atomic<bool>* stop=nullptr) {
        const auto tick=index==intervals ? end : begin+(end-begin)*(double(index)/intervals);
        const double edge=boundaries.empty()?end:*boundaries.begin();
        const bool merged=index>0 && index<intervals && !boundaries.empty() && std::abs(edge-tick)<1.e-7;
        const double fixed=merged ? edge : std::min(tick,edge);
        const bool insert=next_sample<fixed-1.e-7;
        const double t=insert?next_sample:fixed;
        if (dense) {
            // Capture every requested epoch (including adaptive knots) from
            // IAS15's dense output before requesting the following window.
            do {
                if ((stop && *stop) || Clock::now()>=deadline) return false;
            } while (!(world.*dense)(t,end,state.rows,state.mass_kg));
            state.time_s=t;
        } else {
            advance(t,deadline,stop);
            if (world.time_s()!=t) return false;
            state=world.state();
        }
        sampled=t;
        if (insert) --extra;
        else {
            boundaries.erase(t);
            if (merged || t==tick) ++index;
        }
        next_sample=extra ? spacing->next(state) : std::numeric_limits<double>::infinity();
        return true;
    }

    void advance(double t,Clock::time_point deadline,const std::atomic<bool>* stop) {
        while (world.time_s()<t) {
            if (stop && *stop) return;
            const auto start=Clock::now();
            const auto before=world.time_s();
            const double next=std::min(t,before+slice);
            require(next>before,"Invalid forecast step");
            const auto progress=world.advance_to(next);
            require(progress.time_s==next,"Forecast outside coverage");
            if (progress.last_sequence) world.discard_events_through(progress.last_sequence);
            const double dt=std::chrono::duration<double>(Clock::now()-start).count();
            slice=std::max(.05,(next-before)*std::clamp(.035/std::max(dt,1.e-6),.2,4.));
            if (Clock::now()>=deadline && next<t) return;
        }
    }
};

Forecast::Forecast(const Host& host,const Craft& c,double seconds,std::size_t intervals,
                   const std::vector<Node>& scheduled,bool adaptive,Sampler sampler)
    :impl_(std::make_unique<Impl>(host,c,seconds,intervals,scheduled,adaptive,sampler)) { validate(host); }
Forecast::~Forecast()=default;
bool Forecast::done() const { return impl_->index>impl_->intervals; }
double Forecast::progress() const {
    const auto& p=*impl_;
    return ((p.dense?p.sampled:p.world.time_s())-p.begin)/(p.end-p.begin);
}

void Forecast::validate(const Host& host) const {
    const auto& p=*impl_;
    const auto handle=host.handle(p.craft.body.id);
    require(handle.world==p.craft.body.world && handle.generation==p.craft.body.generation &&
            host.time_s()==p.begin && host.revision()==p.revision,"Stale forecast");
}
const std::vector<std::string>& Forecast::columns() const { return impl_->ids; }

void Forecast::set_primaries(const std::map<std::string,std::string>& primaries) {
    auto& p=*impl_;
    std::map<std::string,std::size_t> indices;
    for (std::size_t i=0;i<p.bodies.size();++i) indices.emplace(p.bodies[i].id,i);
    for (std::size_t j=0;j<p.ids.size();++j) {
        if (p.bodies[p.slots[j]].gravity_mass_kg>0.) continue;
        const auto parent=primaries.find(p.ids[j]);
        if (parent!=primaries.end() && indices.count(parent->second))
            p.parents[j]=indices.at(parent->second);
    }
}

std::vector<Sample> Forecast::next() {
    auto& p=*impl_;
    const auto deadline=Clock::now()+std::chrono::milliseconds(180);
    const auto rows=std::max<std::size_t>(1,20000/(p.slots.size()+2));
    std::vector<Sample> samples;
    State state;
    const auto pilot=p.slots.front();
    while (!done() && samples.size()<rows && p.sample(state,deadline)) {
        const auto origin=pilot==p.primary?Row{}:state.rows[p.primary];
        samples.push_back({state.time_s,state.mass_kg[pilot]-p.craft.dry_mass_kg,
                           state.rows[pilot],origin,state.rows[pilot],origin});
        auto& out=samples.back();
        out.context.reserve(p.slots.size()-1);
        for (std::size_t j=1;j<p.slots.size();++j) {
            const auto i=p.slots[j];
            out.context.emplace_back(p.ids[j],state.rows[i]);
            if (p.bodies[i].gravity_mass_kg==0.) out.watched_masses.emplace_back(p.ids[j],state.mass_kg[i]);
        }
        if (Clock::now()>=deadline) break;
    }
    return samples;
}

// Body-major FP64 columns match the complete packed arrays held by Godot.
// Grouping rows here avoids a JSON object and a script call per state vector.
ForecastPage Forecast::block(const std::atomic<bool>& stop) {
    auto& p=*impl_;
    ForecastPage page;
    const auto width=p.slots.size();
    const auto capacity=std::clamp<std::size_t>(49152/width,1,256);
    const auto deadline=Clock::now()+std::chrono::milliseconds(180);
    struct Point { Row row; double mass; };
    std::vector<Point> columns(width*capacity);
    std::vector<std::uint32_t> gaps;
    std::vector<double> times;
    State state;
    while (!done() && !stop && times.size()<capacity && p.sample(state,deadline,&stop)) {
        for (std::size_t j=0;j<width;++j) {
            const auto i=p.slots[j];
            const auto& r=state.rows[i];
            columns[j*capacity+times.size()]={r,state.mass_kg[i]};
            if (p.parents[j]==i) continue;
            const auto rate=relative_rate(r,state.rows[p.parents[j]]);
            const auto dt=state.time_s-p.previous;
            if (p.rates[j].unresolved(dt) && rate.unresolved(dt))
                gaps.push_back(static_cast<std::uint32_t>(times.size()*width+j));
            p.rates[j]=rate;
        }
        times.push_back(state.time_s);
        p.previous=state.time_s;
        if (Clock::now()>=deadline) break;
    }
    page.progress=progress();
    page.more=!done();
    if (stop || times.empty()) return page;
    page.samples=times.size();
    page.gaps=gaps.size();
    page.bytes.reserve((width*8+1)*times.size()*sizeof(double)+gaps.size()*4);
    const auto append=[&](const double* values,std::size_t count) {
        page.bytes.append(reinterpret_cast<const char*>(values),count*sizeof(double));
    };
    append(times.data(),times.size());
    for (std::size_t j=0;j<width;++j) {
        const auto* col=columns.data()+j*capacity;
        for (std::size_t k=0;k<times.size();++k) {
            append(&times[k],1);
            append(col[k].row.data(),6);
        }
        for (std::size_t k=0;k<times.size();++k) append(&col[k].mass,1);
    }
    if (!gaps.empty()) page.bytes.append(reinterpret_cast<const char*>(gaps.data()),gaps.size()*4);
    return page;
}

struct ForecastStream::Impl {
    std::unique_ptr<Forecast> cursor;
    std::atomic<bool> stop{false};
    std::mutex mutex;
    std::condition_variable changed;
    std::deque<ForecastPage> queue;
    double progress{};
    std::exception_ptr failure;
    std::thread worker;

    explicit Impl(std::unique_ptr<Forecast> input):cursor(std::move(input)),worker([this]{run();}) {}
    ~Impl() {
        { std::lock_guard<std::mutex> lock(mutex); stop=true; }
        changed.notify_all();
        worker.join();
    }
    void run() noexcept {
        try {
            while (!stop && !cursor->done()) {
                auto page=cursor->block(stop);
                std::unique_lock<std::mutex> lock(mutex);
                changed.wait(lock,[this]{return stop || queue.size()<2;});
                if (stop) return;
                queue.push_back(std::move(page));
                changed.notify_one();
            }
        } catch (...) {
            std::lock_guard<std::mutex> lock(mutex);
            failure=std::current_exception();
            changed.notify_all();
        }
    }
};

ForecastStream::ForecastStream(std::unique_ptr<Forecast> cursor):impl_(std::make_unique<Impl>(std::move(cursor))) {}
ForecastStream::~ForecastStream()=default;
ForecastPage ForecastStream::poll(const Host& host) {
    auto& p=*impl_;
    p.cursor->validate(host);
    std::unique_lock<std::mutex> lock(p.mutex);
    p.changed.wait_for(lock,std::chrono::milliseconds(12),[&]{return p.failure || !p.queue.empty();});
    if (p.failure) std::rethrow_exception(p.failure);
    if (p.queue.empty()) {
        ForecastPage wait;
        wait.progress=p.progress;
        return wait;
    }
    auto page=std::move(p.queue.front());
    p.progress=page.progress;
    p.queue.pop_front();
    p.changed.notify_one();
    return page;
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
} // namespace orbit_game
