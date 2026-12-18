#include "battle.hpp"

namespace combat {
namespace {
bool train(Turret& gun,const Mount& mount,const Quaternion& pose,Vec3 direction,double t) {
    const Vec3 aim=local(pose,direction);
    const double offset=angle(mount.axis,aim);
    const Vec3 stop=slew(mount.axis,aim,mount.arc);
    gun.pointing=slew(gun.pointing,stop,mount.slew*std::max(0.,t-gun.last_training));
    gun.last_training=t;
    if (offset>mount.arc+1e-9) {gun.state="arc";return false;}
    if (angle(gun.pointing,aim)>1e-7) {gun.state="slew";return false;}
    gun.state="ready";
    return true;
}

bool enabled(const Ship& ship,const Mount& mount) {
    return ship.fire_mode!="hold" && (ship.battery.empty() || ship.battery==mount.id);
}

} // namespace

std::vector<Solution> Battle::aim_guns(const std::vector<Ship*>& batteries,const State& s,
                                       std::vector<Sight> guns) {
    const auto bays=guns.size();
    std::vector<CloudTrial> paths;
    std::vector<Turret*> turrets;
    for (auto* ship:batteries) {
        if (ship->target.empty() || ship->fire_mode=="bearing" || ship->fire_mode=="hold") continue;
        const auto& target=ships.at(ship->target);
        for (std::size_t i=0;i<ship->guns.size();++i) {
            auto& gun=ship->guns[i];
            const auto& mount=ship->fit.mounts[i];
            if (!enabled(*ship,mount) || !gun.rounds || s.time_s<gun.next_shot) continue;
            guns.push_back({ship->primary,target.id,muzzle(*ship,mount,s),mount.speed});
            turrets.push_back(&gun);
            paths.push_back({ship,&mount,&target,{}});
        }
    }
    auto solutions=intercepts(environment,s,guns);
    std::size_t count=0;
    for (std::size_t i=0;i<turrets.size();++i) {
        auto& gun=*turrets[i];
        gun.aim=solutions[bays+i];
        gun.estimate=0.;
        if (!gun.aim.valid) continue;
        paths[count]=paths[i];
        paths[count].aim=gun.aim;
        turrets[count]=&gun;
        ++count;
    }
    paths.resize(count);
    const auto projections=forecast_clouds(environment,s,paths);
    for (std::size_t i=0;i<count;++i) {
        auto& gun=*turrets[i];
        gun.estimate=std::min(gun.rounds,paths[i].mount->burst)*projections[i].fraction;
    }
    solutions.resize(bays);
    return solutions;
}

void Battle::fire_gun(Ship& ship,const State& s) {
    const double t=s.time_s;
    bool manual=ship.fire_mode=="bearing",fired=false;
    const auto pose=s.orientations_xyzw[ship.slot];
    for (std::size_t i=0;i<ship.guns.size();++i) {
        auto& gun=ship.guns[i];
        const auto& mount=ship.fit.mounts[i];
        if (!enabled(ship,mount)) {
            gun.state="hold";
            continue;
        }
        if (gun.rounds==0) {gun.state="empty";continue;}
        const Row from=muzzle(ship,mount,s);
        const int shots=std::min(gun.rounds,mount.burst);
        if (manual) {
            gun.aim={true,ship.bearing,{},0.,0.,mount.speed};
            gun.estimate=0.;
        } else {
            if (ship.target.empty()) {gun.state="none";continue;}
            // A cached estimate can train a reloading gun, never authorize fire.
            if (t<gun.next_shot) {
                if (gun.aim.valid) {
                    train(gun,mount,pose,gun.aim.aim,t);
                    gun.state=t<gun.loaded?"reload":"saving";
                }
                continue;
            }
            if (!gun.aim.valid) {
                gun.estimate=0.;
                gun.state="no_arc";
                gun.next_shot=t+1.;
                continue;
            }
        }
        if (!train(gun,mount,pose,gun.aim.aim,t)) continue;
        if (t<gun.loaded) {gun.state="reload";continue;}
        if (ship.fire_mode=="economy" && gun.estimate<.5) {
            gun.state="saving";
            gun.next_shot=t+(gun.aim.seconds>15.?1.:tick);
            continue;
        }
        if (packets.size()>=packet_limit &&
            std::count_if(packets.begin(),packets.end(),[](auto& x){return !x.missile;})>=int(packet_limit)) {
            gun.state="saturated";continue;
        }
        Packet p;
        p.id="C"+std::to_string(++packet_sequence);
        p.owner=ship.id;
        p.blue=ship.blue;
        p.target=manual?"":ship.target;
        p.phase="ballistic";
        p.created=t;
        p.motion=row(pos(from),vel(from)+gun.aim.aim*mount.speed);
        p.emitted=p.count=shots;
        p.eta=gun.aim.seconds;
        p.damage=mount.damage;
        p.spread=Spread::launch(from,pose,gun.aim.aim,mount.speed,mount.precision);
        packets.push_back(p);
        gun.loaded=t+mount.reload;
        gun.next_shot=gun.loaded;
        gun.rounds-=shots;
        ship.stats.fired+=shots;
        ++ship.stats.salvos;
        record(t,"burst",ship.id,p.target,shots,p.eta);
        fired=true;
    }
    if (fired && (manual || ship.fire_mode=="single")) ship.fire_mode="hold";
}

// Valid for one accepted flight interval. Pointers never outlive this
// stack frame. The catalog and packet member lists do not change until all
// Jolt and statistical events from that interval have been consumed.
struct Track {
    Ship* hull;
    Packet* group;
    Vec3 start,delta;
    Quaternion pose;
};
struct Extent {
    Vec3 center,half;
    std::size_t track;
};
struct SweptHulls {
    std::vector<Track> tracks;
    std::vector<Extent> bounds;
    std::vector<std::size_t> slots;
    double reach=0.;
    std::size_t vessels=0;
    explicit SweptHulls(std::size_t count,std::size_t size):slots(size,count) {
        tracks.reserve(count);
        bounds.reserve(count);
    }
    void add(Ship& v,Packet* group,Vec3 start,Vec3 delta,const Quaternion& pose) {
        const auto i=tracks.size();
        if (!group) slots.at(v.slot)=i;
        tracks.push_back({&v,group,start,delta,pose});
        const auto& d=v.fit.size;
        const double radius=std::max(v.fit.radius,.5*std::max({d[0],d[1],d[2]}));
        Extent e{start+delta*.5,{},i};
        for (int k=0;k<3;++k) e.half[k]=.5*std::abs(delta[k])+radius;
        reach=std::max(reach,e.half[0]);
        bounds.push_back(e);
    }
    void sort() {
        std::sort(bounds.begin(),bounds.end(),[](auto& a,auto& b){return a.center[0]<b.center[0];});
    }
    // A conservative broad phase only. Include both swept extents plus
    // rounding slack for the rebased FP64 chord and Jolt's FP32 radii.
    template<class Visit> void query(Vec3 a,Vec3 delta,double radius,Visit visit) const {
        const auto center=a+delta*.5;
        Vec3 half;
        for (int k=0;k<3;++k)
            half[k]=.5*std::abs(delta[k])+radius+.01+
                1.e-13*(std::abs(a[k])+std::abs(delta[k]))+2.e-6*(radius+reach);
        const auto lo=center[0]-half[0]-reach,hi=center[0]+half[0]+reach;
        auto it=std::lower_bound(bounds.begin(),bounds.end(),lo,
            [](const Extent& x,double limit){return x.center[0]<limit;});
        for (;it!=bounds.end() && it->center[0]<=hi;++it) {
            const auto v=it->center-center;
            if (std::abs(v[0])<=it->half[0]+half[0] && std::abs(v[1])<=it->half[1]+half[1] &&
                std::abs(v[2])<=it->half[2]+half[2]) visit(it->track);
        }
    }
};

std::vector<orbit::Event> Battle::query_contacts(const State& state,const State& flight,
                                                 const std::vector<std::size_t>& slots,const SweptHulls& targets) {
    const double dt=state.time_s-previous.time_s;
    // A local SDK world asks Jolt for continuous sphere sweeps. Rebase each
    // chord to the same start, no gravity or inferred contact on this path.
    std::vector<BodySpec> batch;
    batch.reserve(environment.sources.size()+packets.size()+missile_limit);
    auto add=[&](const string& id,Vec3 p,Vec3 q,double radius) {
        batch.push_back(particle(id,row(p,(q-p)*(1./dt))));
        batch.back().radius_m=radius;
    };
    for (const auto& b:environment.sources) add(b.id,pos(at(previous,b.id)),pos(at(state,b.id)),b.radius_m);
    // The flight world already handles ship/ship and ship/body contacts.
    // In this world only a missile can make a physical hit on a ship.
    std::vector<unsigned char> candidates(targets.vessels);
    for (std::size_t i=targets.vessels;i<targets.tracks.size();++i) {
        const auto& missile=targets.tracks[i];
        targets.query(missile.start,missile.delta,missile.hull->fit.radius,[&](std::size_t j){
            if (j<targets.vessels) candidates[j]=1;
        });
    }
    for (std::size_t i=0;i<targets.vessels;++i) if (candidates[i]) {
        const auto& t=targets.tracks[i];
        add(t.hull->id,t.start,pos(t.hull->motion(state)),t.hull->fit.radius);
    }
    for (std::size_t i=0;i<packets.size();++i) {
        const auto& p=packets[i];
        const auto end=pos(flight.rows.at(slots.at(i)));
        if (p.missile) {
            for (const auto& member:p.members)
                add(member.ship.id,pos(p.motion)+member.offset,end+member.offset,member.ship.fit.radius);
        } else add(p.id,pos(p.motion),end,.01);
    }
    sweeps.remove_many(probes);
    probes=sweeps.spawn_many(batch);
    const double epoch=sweeps.time_s();
    auto end=sweeps.advance_to(epoch+dt);
    auto events=sweeps.events(sweep_cursor,"contact.begin");
    sweep_cursor=end.last_sequence;
    sweeps.discard_events_through(sweep_cursor);
    for (auto& e:events) e.time_s=previous.time_s+(e.time_s-epoch);
    std::stable_sort(events.begin(),events.end(),[](const auto& a,const auto& b){return a.time_s<b.time_s;});
    return events;
}

double fuse_range(const Packet& p) {
    if (p.contact_only || p.members.empty()) return 0.;
    const auto& w=p.members.front().ship.fit.warhead;
    return p.interceptor?w.intercept_proximity:w.proximity;
}

// Proximity is a game sensor, not a physical impact. Find the first
// crossing along the relative chord, even if both endpoints are outside.
std::optional<double> fuse_crossing(Vec3 r,Vec3 delta,double radius) {
    if (!(radius>0.)) return {};
    const double c=dot(r,r)-radius*radius;
    if (c<=0.) return 0.;
    const double b=dot(r,delta);
    if (b>=0.) return {};
    const double d=b*b-dot(delta,delta)*c;
    if (d<0.) return {};
    const double u=c/(-b+std::sqrt(d));
    if (u<=1.) return u;
    return {};
}

namespace {
void intercepted(Battle& b,Ship& owner,const Ship& victim,double time,bool missile) {
    if (victim.blue==owner.blue) return;
    ++owner.stats.intercepted;
    if (missile) {
        ++owner.stats.missile_kills;
        b.record(time,"intercept",owner.id,victim.id,1.);
    }
}

// A shell stays hollow. Its centre coasts in the same SDK world as the
// ballistic packets. New bursts start part-way through a committed chord.
struct ShellMotion {
    Vec3 start,delta;
    double from;
};
struct ShellPass {
    Battle& battle;
    const SweptHulls& hulls;
    const State& state;
    const State& flight;
    const std::vector<std::size_t>& slots;
    std::vector<ShellMotion> motion;
    double cursor,dt;

    ShellPass(Battle& b,const SweptHulls& tracks,const State& current,const State& propagated,
              const std::vector<std::size_t>& indices,std::size_t first):
        battle(b),hulls(tracks),state(current),flight(propagated),slots(indices),
        cursor(b.previous.time_s),dt(current.time_s-cursor) {
        motion.reserve(b.shells.size());
        for (auto& shell:b.shells) {
            const auto& end=flight.rows.at(first);
            if (flight.ids.at(first++)!=shell.id) throw std::logic_error("Shell identity changed");
            motion.push_back({pos(shell.motion),pos(end)-pos(shell.motion),cursor});
            shell.motion=end;
        }
    }

    void burst(const Track& rocket,const Track& target,double u,double time) {
        auto& missile=*rocket.hull;
        if (!missile.alive() || !target.hull->alive()) return;
        const auto& w=missile.fit.warhead;
        auto& owner=battle.ships.at(rocket.group->owner);
        const auto origin=rocket.start+rocket.delta*u;
        const auto idx=static_cast<std::size_t>(rocket.group-battle.packets.data());
        const auto initial=vel(rocket.group->motion);
        const auto velocity=initial+(vel(flight.rows.at(slots.at(idx)))-initial)*u;
        missile.damage(missile.hp,"hull");
        battle.record(time,"burst_fuze",missile.id,target.hull->id,w.fragments,
                      length(target.start+target.delta*u-origin));
        ++owner.stats.bursts;
        owner.stats.fragments+=w.fragments;
        Shell cloud;
        cloud.id="F."+missile.id;
        cloud.owner=owner.id;
        cloud.missile=missile.id;
        cloud.epoch=time;
        cloud.power=w.fragment_damage;
        cloud.speed=w.fragment_speed;
        cloud.range=w.range;
        cloud.emitted=w.fragments;
        cloud.motion=row(origin,velocity);
        cloud.seed();
        if (state.time_s>time) {
            auto sources=battle.environment.bodies(battle.previous);
            for (auto& source:sources) {
                const auto& last=at(state,source.id);
                source.position_m=source.position_m+(pos(last)-source.position_m)*u;
                source.velocity_m_s=source.velocity_m_s+(vel(last)-source.velocity_m_s)*u;
            }
            sources.push_back(particle(cloud.id,cloud.motion));
            orbit::World coast(battle.environment.interval(time,state.time_s-time),std::move(sources));
            coast.advance_to(state.time_s);
            cloud.motion=coast.state().rows.back();
        }
        motion.push_back({origin,pos(cloud.motion)-origin,time});
        battle.shells.push_back(std::move(cloud));
    }

    void advance(double until) {
        if (until<=cursor) return;
        struct Arrival {Dose dose;std::size_t index;};
        std::vector<Arrival> arrivals;
        std::vector<Receiver> candidates;
        for (std::size_t i=0;i<motion.size();++i) {
            auto& cloud=battle.shells[i];
            const auto& path=motion[i];
            const double t0=std::max(cursor,path.from),t1=std::min(until,cloud.end());
            if (t1<=t0 || cloud.open.empty()) continue;
            const auto elapsed=state.time_s-path.from;
            const auto start=path.start+path.delta*((t0-path.from)/elapsed);
            const auto travel=path.delta*((t1-t0)/elapsed);
            const auto a=(t0-battle.previous.time_s)/dt,b=(t1-t0)/dt;
            candidates.clear();
            hulls.query(start,travel,cloud.radius(t1),[&](std::size_t k){
                const auto& t=hulls.tracks[k];
                if (!t.hull->alive() || t.hull->id==cloud.missile) return;
                candidates.push_back({(t.start-start)+t.delta*a,t.delta*b-travel,t.hull->fit.size,t.pose,k});
            });
            for (const auto& dose:sweep_shell(cloud,t0,t1,candidates)) arrivals.push_back({dose,i});
        }
        std::stable_sort(arrivals.begin(),arrivals.end(),[](const auto& a,const auto& b){return a.dose.time<b.dose.time;});
        for (const auto& item:arrivals) {
            const auto& d=item.dose;
            auto& victim=*hulls.tracks[d.slot].hull;
            auto& source=battle.ships.at(battle.shells[item.index].owner);
            source.stats.fragment_hits+=d.fragments;
            if (!victim.alive()) continue;
            battle.hurt(victim,&source,d.damage,d.time,"fragments",d.fragments);
            if (victim.fit.missile && !victim.alive()) {
                battle.record(d.time,"detonate",victim.id,"hull");
                intercepted(battle,source,victim,d.time,true);
            }
        }
        cursor=until;
    }
};
} // namespace

void Battle::fly_packets(const State& state) {
    if (packets.empty() && shells.empty()) return;
    const double dt=state.time_s-previous.time_s;
    auto bodies=environment.bodies(previous);
    std::vector<orbit::Input> inputs;
    const auto base=environment.spec.mode==orbit::Mode::Rail?environment.sources.size():0;
    std::vector<std::size_t> slots;
    slots.reserve(packets.size());
    inputs.reserve(packets.size());
    bodies.reserve(bodies.size()+packets.size()*7);
    for (auto& p:packets) {
        slots.push_back(base+bodies.size());
        if (p.missile) {
            auto body=p.members.front().ship.body(p.motion,unit(vel(p.motion)),p.mass);
            body.id=p.id;
            bodies.push_back(std::move(body));
        } else bodies.push_back(particle(p.id,p.motion));
        if (!p.missile) p.spread.append(bodies,p.id);
        if (p.missile) {
            if (const auto target=target_motion(p,previous)) guide(environment,p,previous,*target,inputs,dt);
            else p.phase="lost";
        }
    }
    const auto first_shell=base+bodies.size();
    for (const auto& shell:shells) bodies.push_back(particle(shell.id,shell.motion));
    // Use the same physical clock, SI origin and gravity sources as the flight Host.
    orbit::World ballistic(environment.interval(previous.time_s,dt),std::move(bodies));
    ballistic.schedule_many(inputs);
    ballistic.advance_to(state.time_s);
    auto flight=ballistic.state();
    // Slots are short-lived indices into this one generated world only.
    for (std::size_t i=0;i<slots.size();++i)
        if (flight.ids.at(slots[i])!=packets[i].id) throw std::logic_error("Unexpected packet ID");
    SweptHulls targets(ships.size()+missiles_in_flight(),state.ids.size());
    for (auto& [_,ship]:ships) if (ship.alive()) {
        const auto a=pos(ship.motion(previous));
        targets.add(ship,nullptr,a,pos(ship.motion(state))-a,state.orientations_xyzw[ship.slot]);
    }
    targets.vessels=targets.tracks.size();
    for (std::size_t i=0;i<packets.size();++i) {
        auto& p=packets[i];
        if (!p.missile) continue;
        const auto target=target_motion(p,previous);
        const auto direction=target?unit(pos(*target)-pos(p.motion)):unit(vel(p.motion));
        const auto displacement=pos(flight.rows[slots[i]])-pos(p.motion);
        const auto rotation=align(bow,direction);
        for (auto& m:p.members) targets.add(m.ship,&p,pos(p.motion)+m.offset,displacement,rotation);
    }
    targets.sort();
    ShellPass fragments(*this,targets,state,flight,slots,first_shell);
    auto contacts=packets.empty()?std::vector<orbit::Event>{}:query_contacts(state,flight,slots,targets);
    // String lookup is needed only for a real contact event. Keep the
    // common no-contact path free of per-ship tree allocations.
    std::map<string,Packet*> clouds;
    std::map<string,Track*> weapons;
    if (!contacts.empty()) {
        for (auto& p:packets) if (!p.missile) clouds.emplace(p.id,&p);
    }
    for (auto& t:targets.tracks) if (t.group) weapons.emplace(t.hull->id,&t);
    struct Exposure {
        double time;
        Packet* packet;
        Ship* victim;
        Projection shape;
        double loss,offset;
        const Track* rocket=nullptr;
        const Track* aim=nullptr;
    };
    std::vector<Exposure> events;
    for (std::size_t i=targets.vessels;i<targets.tracks.size();++i) {
        const auto& t=targets.tracks[i];
        const auto& p=*t.group;
        const auto range=fuse_range(p);
        if (range<=0. || p.phase=="lost") continue;
        const Track* aim=nullptr;
        if (p.interceptor) {
            auto it=weapons.find(p.target);
            if (it!=weapons.end()) aim=it->second;
        } else {
            auto k=targets.slots.at(ships.at(p.target).slot);
            if (k<targets.vessels) aim=&targets.tracks[k];
        }
        if (!aim) continue;
        auto u=fuse_crossing(aim->start-t.start,aim->delta-t.delta,range);
        if (u) events.push_back({previous.time_s+*u*dt,t.group,aim->hull,{},0.,*u,&t,aim});
    }
    for (std::size_t i=0;i<packets.size();++i) {
        auto& p=packets[i];
        if (p.missile) continue;
        auto start=p.spread.columns();
        p.spread.read(flight,p.id,slots[i]+1);
        const auto end=p.spread.columns();
        const auto delta=pos(flight.rows[slots[i]])-pos(p.motion);
        double variance=.0625;
        for (int k=0;k<3;++k) variance+=std::max(dot(start[k],start[k]),dot(end[k],end[k]));
        // The existing 9-sigma cutoff is per projected axis. Even the
        // corner of that box lies inside this conservative radial bound.
        const double extent=std::sqrt(162.*variance);
        auto test=[&](std::size_t k) {
            const auto& target=targets.tracks[k];
            const auto& id=target.hull->id;
            if (p.owner==id) return;
            // Fluence across a plane normal to relative travel is statistical
            // damage. The centre is not a solid collider against a vessel.
            const auto r=target.start-pos(p.motion),change=target.delta-delta;
            if (dot(change,change)<1e-16) return;
            const double u=closest_time(r,change);
            if (u<0. || u>1.) return;
            const Vec3 offset=r+change*u;
            const auto& size=target.hull->fit.size;
            const double reach=extent+.5*std::max({size[0],size[1],size[2]});
            if ((id!=p.target && dot(offset,offset)>reach*reach) || p.passed.count(id)) return;
            Cloud columns;
            for (int k=0;k<3;++k) columns[k]=start[k]+(end[k]-start[k])*u;
            const auto shape=project(columns,target.hull->fit.size,target.pose,change,offset);
            if (shape.fraction>0. || id==p.target) {
                const double per_hit=p.damage*kinetic_scale(length(change)/dt);
                events.push_back({previous.time_s+u*dt,&p,target.hull,shape,per_hit,length(offset)});
                p.passed.insert(id);
            }
        };
        // Include the intended target unconditionally for miss telemetry.
        auto index=targets.tracks.size();
        if (!p.target.empty()) index=targets.slots.at(ships.at(p.target).slot);
        if (index<targets.vessels) test(index);
        targets.query(pos(p.motion),delta,extent,[&](std::size_t k) {if (k!=index) test(k);});
        p.eta=std::max(0.,p.eta-dt);
    }
    std::stable_sort(events.begin(),events.end(),[](const auto& a,const auto& b){return a.time<b.time;});
    auto apply=[&](const Exposure& e) {
        fragments.advance(e.time);
        if (!e.victim->alive() || e.packet->count==0.) return;
        if (e.rocket) {
            fragments.burst(*e.rocket,*e.aim,e.offset,e.time);
            return;
        }
        auto& owner=ships.at(e.packet->owner);
        // Each hull receives only its still-uncovered launch-error rays.
        // The remaining count is an accounting limit, not a new density.
        const double open=expose(e.packet->covered,e.shape);
        const double hits=std::min(e.packet->count,e.packet->emitted*open);
        e.packet->count-=hits;
        const double shaded=e.packet->emitted*e.shape.fraction-hits;
        if (shaded>1.e-6)
            record(e.time,"screened",e.packet->id,e.victim->id,hits,shaded);
        owner.stats.expected+=hits;
        if (hits*e.loss>1.e-9) {
            hurt(*e.victim,&owner,hits*e.loss,e.time,"cloud",hits);
            if (!e.victim->alive() && e.victim->fit.missile) {
                record(e.time,"detonate",e.victim->id,"hull");
                intercepted(*this,owner,*e.victim,e.time,false);
            }
        } else if (e.victim->id==e.packet->target && e.shape.fraction==0.) {
            record(e.time,"wide",e.packet->id,e.victim->id,e.offset,e.shape.major);
        }
    };
    // A missile intercepted earlier in the interval cannot subsequently
    // inflict direct damage. Process physical and statistical events in order.
    auto event=events.begin();
    for (const auto& hit:contacts) {
        while (event!=events.end() && event->time<hit.time_s) apply(*event++);
        fragments.advance(hit.time_s);
        if (hit.bodies.size()!=2) continue;
        auto a=weapons.find(hit.bodies[0]),b=weapons.find(hit.bodies[1]);
        if (a!=weapons.end() && b!=weapons.end()) {
            auto& first=*a->second;
            auto& second=*b->second;
            if (!first.hull->alive() || !second.hull->alive()) continue;
            for (auto* t:{&first,&second}) {
                auto& victim=t==&first?*second.hull:*first.hull;
                if (t->group->interceptor && t->group->target==victim.id)
                    intercepted(*this,ships.at(t->group->owner),victim,hit.time_s,true);
                record(hit.time_s,"collision",t->hull->id,victim.id);
                t->hull->damage(t->hull->hp,"hull");
            }
            continue;
        }
        for (const auto& id:hit.bodies) {
            const auto& other=hit.bodies[hit.bodies[0]==id?1:0];
            const bool surface=std::any_of(environment.sources.begin(),environment.sources.end(),
                [&](const auto& b){return b.id==other;});
            if (clouds.count(id) && surface && clouds.at(id)->count>0.) {
                auto& cloud=*clouds.at(id);
                ++ships.at(cloud.owner).stats.blocked;
                record(hit.time_s,"surface",id,other,cloud.count);
                cloud.count=0.;
                continue;
            }
            auto it=weapons.find(id);
            if (it==weapons.end() || !it->second->hull->alive()) continue;
            auto& missile=*it->second->hull;
            auto& group=*it->second->group;
            if (ships.count(other)) {
                auto& owner=ships.at(group.owner);
                ++owner.stats.hits;
                hurt(ships.at(other),&owner,missile.fit.damage,hit.time_s,"impact",1.);
            } else if (surface) {
                ++ships.at(group.owner).stats.blocked;
                record(hit.time_s,"surface",id,other,1.);
            } else continue;
            missile.damage(missile.hp,"hull");
        }
    }
    while (event!=events.end()) apply(*event++);
    fragments.advance(state.time_s);
    shells.erase(std::remove_if(shells.begin(),shells.end(),[&](const auto& x){
        return x.end()<=state.time_s || x.open.empty();
    }),shells.end());
    for (std::size_t i=0;i<packets.size();++i) {
        auto& p=packets[i];
        p.motion=flight.rows[slots[i]];
        if (!p.missile) continue;
        p.members.erase(std::remove_if(p.members.begin(),p.members.end(),
            [](const auto& m){return !m.ship.alive();}),p.members.end());
        p.count=p.members.size();
        p.mass=flight.mass_kg[slots[i]];
    }
    // All member motions must have the same committed epoch before
    // interceptors observe them, regardless of vector order.
    for (auto& p:packets) if (p.missile && p.count>0.) {
        const auto target=target_motion(p,state);
        const auto missed=target && (p.phase=="terminal" || p.phase=="coast") &&
            dot(pos(*target)-pos(p.motion),vel(*target)-vel(p.motion))>0.;
        if (!target || missed) {
            record(state.time_s,"miss",p.id,p.target,p.count,p.miss);
            p.count=0.;
        }
    }
    packets.erase(std::remove_if(packets.begin(),packets.end(),[](auto& p){return p.count<1e-7;}),packets.end());
}
} // namespace combat
