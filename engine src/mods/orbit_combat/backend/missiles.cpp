#include "battle.hpp"
#include <propulsion.hpp>
#include <limits>

namespace combat {
namespace {
constexpr double horizon=900.,g0=orbit::propulsion::standard_gravity_m_s2;
constexpr std::size_t max_drones=64;
bool can_see(const Environment& env,const State& s,Vec3 a,Vec3 b) {
    // Optical occlusion only. No physical contact is inferred.
    const auto ray=b-a;
    for (const auto& body:env.sources) {
        const auto r=a-pos(at(s,body.id));
        if (length(r+ray*std::clamp(closest_time(r,ray),0.,1.))<body.radius_m) return false;
    }
    return true;
}
Vec3 offset(int n,int count,Vec3 direction,double pitch) {
    return normal(direction)*((n-.5*(count-1))*pitch);
}
// Optical exposure only, never a physical contact event. Sort receiver
// centres once per tick. Clip queries by the laser threshold, not by an
// engagement distance. A hull that survives still shadows the target.
class Receivers {
    struct Entry {Ship* ship;Vec3 center;};
    std::vector<Entry> ordered;
    const State& state;
    double bound=0.;
public:
    double minimum=std::numeric_limits<double>::infinity();
    Receivers(const State& s,std::map<string,Ship>& ships):state(s) {
        ordered.reserve(ships.size());
        for (auto& [_,ship]:ships) if (ship.alive()) {
            ordered.push_back({&ship,pos(ship.motion(s))});
            minimum=std::min(minimum,ship.fit.laser_threshold);
            const auto& size=ship.fit.size;
            bound=std::max(bound,.5*std::max({size[0],size[1],size[2]}));
        }
        std::sort(ordered.begin(),ordered.end(),[](auto& a,auto& b){return a.center[0]<b.center[0];});
    }
    Ship* obstruct(const Ship& source,const Ship* aim,Vec3 end,double limit) const {
        if (ordered.size()<=(aim?2u:1u)) return nullptr;
        const auto start=pos(source.motion(state));
        const auto delta=end-start;
        const double distance=length(delta);
        if (distance<1.e-10) return nullptr;
        const auto ray=delta*(1./distance);
        const double stop=start[0]+ray[0]*std::min(distance,limit);
        const double low=std::min(start[0],stop)-bound,high=std::max(start[0],stop)+bound;
        auto it=std::lower_bound(ordered.begin(),ordered.end(),low,[](const auto& e,double x){return e.center[0]<x;});
        double nearest=distance;
        Ship* hit=nullptr;
        for (;it!=ordered.end() && it->center[0]<=high;++it) {
            auto* hull=it->ship;
            if (hull==&source || hull==aim) continue;
            const auto r=it->center-start;
            const auto t=dot(r,ray);
            if (t<=0. || t>=distance || t>limit+bound) continue;
            const auto v=r-ray*t;
            if (dot(v,v)>bound*bound) continue;
            auto p=local(state.orientations_xyzw[hull->slot],v);
            auto u=local(state.orientations_xyzw[hull->slot],ray);
            for (int k=0;k<3;++k) {
                p[k]*=2./hull->fit.size[k];
                u[k]*=2./hull->fit.size[k];
            }
            const auto a=dot(u,u),b=dot(p,u),c=dot(p,p)-1.;
            const double det=b*b-a*c;
            if (det<0.) continue;
            const double entry=t+(b-std::sqrt(det))/a;
            if (entry<nearest) {nearest=entry;hit=hull;}
        }
        return hit;
    }
};
} // namespace

// Independent per beam, exponential in actual metres. The threshold gates
// the complete rate before integration over the exposure interval.
double laser_rate(double power,double distance,double period,double threshold) {
    const double received=power*std::exp2(-2.*distance/period);
    return received>threshold?received:0.;
}

void guide(const Environment& env,Packet& m,const State& previous,const Row& target,std::vector<orbit::Input>& inputs,double dt) {
    const auto& design=m.members.front().ship.fit;
    const double thrust=design.thrust,missile_dry=design.dry,missile_isp=design.isp;
    const Vec3 r=pos(target)-pos(m.motion),v=vel(target)-vel(m.motion);
    const double distance=length(r),rate=-dot(unit(r),v);
    const double speed_budget=remaining_dv(m.mass,missile_dry,missile_isp);
    const double tgo=distance/std::max(1.,rate);
    m.eta=std::min(tgo,1e7);
    m.miss=length(r+v*std::max(0.,closest_time(r,v)));
    if (speed_budget<.03 || thrust<=0.) {m.phase="coast";return;}
    const double a=thrust/m.mass;
    // Move from orbital pursuit to terminal control when there are only a
    // handful of corrections left, or a correction takes most of the coast.
    // Once in terminal, re-observe the target on every combat tick.
    const bool terminal=m.phase=="terminal" || (rate>0. &&
        (tgo<12. || m.miss>.18*a*tgo*tgo));
    if (terminal) {
        m.phase="terminal";
        const double t=std::max(.5*dt,tgo);
        m.demand=(r+v*t+m.lane)*(1./t);
    } else if (previous.time_s>=m.next_guide) {
        m.phase="pursuit";
        m.next_guide=previous.time_s+2.;
        // Feasible coasts are scored on both arrival time and the cost of
        // reversing an evader's lateral motion. Keep a terminal reserve.
        const double lead=std::clamp(distance/std::max(500.,rate+.32*speed_budget),.5,horizon);
        const std::vector<double> times{lead*.8,lead,lead*1.25,lead*1.6,lead*2.,tgo};
        const auto changes=pursuit_arcs(env,previous,m.members.front().ship.primary,m.target,target,m.motion,
                                        std::min(horizon,2.*lead+2.),times);
        double best=1e99;
        m.demand={};
        for (std::size_t i=0;i<times.size();++i) {
            const double t=times[i];
            const auto& change=changes[i];
            if (t<=dt || !change) continue;
            double cost=length(*change);
            const double reserve=std::min(.28*speed_budget,12.*t);
            double score=t+.018*cost+.24*std::max(0.,cost+reserve-speed_budget)
                +.3*std::max(0.,cost-.65*a*t);
            if (score<best) {best=score;m.demand=*change;m.eta=t;}
        }
        if (best==1e99) {m.phase="search"; return;}
    }
    // A complete cohort shares one manoeuvre history and one representative
    // mass. Interception removes members, not fuel from those that remain.
    double wanted=length(m.demand);
    if (wanted<.01 || (terminal && m.miss<.25)) return;
    const double force=std::min({thrust,.999999*(m.mass-missile_dry)*missile_isp*g0/dt,
                                 m.mass*wanted/dt});
    if (force<=0.) return;
    const Vec3 direction=unit(m.demand);
    orbit::propulsion::Burn burn{previous.time_s,missile_isp,direction,{{0.,force},{dt,force}}};
    orbit::propulsion::Plan plan(m.id,missile_dry,m.mass-missile_dry,{burn});
    inputs.push_back(plan.inputs().front());
    m.demand=direction*std::max(0.,wanted-remaining_dv(m.mass,plan.mass_at(previous.time_s+dt),missile_isp));
}


std::size_t Battle::missiles_in_flight() const {
    std::size_t count=0;
    for (const auto& p:packets) count+=p.members.size();
    return count;
}

const Member* Battle::member(const string& id,const Packet** packet) const {
    for (const auto& p:packets) if (p.missile && p.count>0.)
        for (const auto& m:p.members) if (m.ship.id==id && m.ship.alive()) {
            if (packet) *packet=&p;
            return &m;
        }
    return nullptr;
}

std::optional<Row> Battle::target_motion(const Packet& p,const State& s) const {
    if (!p.interceptor) {
        const auto& v=ships.at(p.target);
        if (v.alive()) return v.motion(s);
    } else {
        const Packet* path=nullptr;
        if (auto* object=member(p.target,&path))
            return row(pos(path->motion)+object->offset,vel(path->motion));
    }
    return std::nullopt;
}

bool Battle::fire_missiles(Ship& ship,const State& s,const Solution& solution,bool automatic) {
    if (!ship.queued || (ship.target.empty() && ship.queued_missile.empty()) || s.time_s<ship.tube_ready ||
        missiles_in_flight()+ship.queued>missile_limit) return false;
    auto* item=ship.cargo(ship.queued_type);
    if (!item || !item->craft->missile || item->count<ship.queued)
        throw std::logic_error("Invalid missile allocation");
    const auto& design=*item->craft;
    const auto& shooter=ship.motion(s);
    Packet swarm;
    swarm.interceptor=!ship.queued_missile.empty();
    swarm.target=swarm.interceptor?ship.queued_missile:ship.target;
    swarm.contact_only=ship.contact_only;
    const auto target=target_motion(swarm,s);
    if (!target) return false;
    // Automated releases require an orbital intercept. A human may still
    // deliberately send a powered pursuit onto an initially unmatched arc.
    if (automatic && !swarm.interceptor && !solution.valid) return false;
    auto direction=solution.valid?solution.aim:unit(pos(*target)-pos(shooter));
    swarm.id="S"+std::to_string(++packet_sequence);
    swarm.owner=ship.id;
    swarm.blue=ship.blue;
    swarm.phase="pursuit";
    swarm.missile=true;
    swarm.created=s.time_s;
    swarm.motion=row(pos(shooter)+direction*(ship.fit.radius+design.radius+1.),vel(shooter)+direction*item->eject);
    swarm.eta=solution.seconds;
    swarm.count=ship.queued;
    swarm.mass=design.dry+design.fuel;
    for (int i=0;i<ship.queued;++i) {
        Member member;
        member.ship.id="M"+std::to_string(++missile_sequence);
        member.ship.name=design.name;
        member.ship.primary=ship.primary;
        member.ship.blue=ship.blue;
        member.ship.target=swarm.target;
        member.ship.carrier=ship.id;
        member.ship.equip(design);
        member.offset=offset(i,ship.queued,direction,item->pitch);
        swarm.members.push_back(std::move(member));
    }
    packets.push_back(std::move(swarm));
    ship.tube_ready=s.time_s+ship.fit.reload;
    ship.stats.launched+=ship.queued;
    item->count-=ship.queued;
    const auto& launched=packets.back();
    if (launched.interceptor) ship.stats.interceptors+=ship.queued;
    record(s.time_s,launched.interceptor?"intercept_launch":"launch",ship.id,launched.target,ship.queued,solution.seconds);
    ship.queued=0;
    ship.queued_type.clear();
    ship.queued_missile.clear();
    ship.contact_only=false;
    if (!ship.blue && !first_launch) {alert=true;first_launch=true;}
    return true;
}

void split_members(Packet& p,const Row& target,double radius,std::vector<Packet>& split) {
    const auto r=pos(target)-pos(p.motion),v=vel(target)-vel(p.motion);
    const double closing_speed=-dot(unit(r),v);
    const double left=length(r)/std::max(1.,closing_speed);
    // Split before terminal control. A shorter-range shot may require
    // separate tracks on the very tick the bay opens.
    double acceleration=p.members.front().ship.fit.thrust/p.mass;
    const double miss=length(r+v*std::max(0.,closest_time(r,v)));
    const bool final=closing_speed>0. && (left<=12.+tick || miss>.18*acceleration*left*left);
    if (!final && p.members.size()>1) return;
    auto n=p.members.size();
    double extent=0.;
    for (const auto& m:p.members) extent=std::max(extent,length(m.offset));
    const double scale=std::min(1.,.65*radius/std::max(.01,extent));
    for (std::size_t i=0;i<n;++i) {
        auto& m=p.members[i];
        Packet single;
        single.id=m.ship.id;
        single.owner=p.owner;
        single.blue=p.blue;
        single.target=p.target;
        single.interceptor=p.interceptor;
        single.contact_only=p.contact_only;
        single.mass=p.mass;
        single.count=1.;
        single.created=p.created;
        single.eta=std::min(1.e7,left);
        single.miss=p.miss;
        single.phase=final?"terminal":"pursuit";
        single.missile=true;
        single.expanded=true;
        single.motion=row(pos(p.motion)+m.offset,vel(p.motion));
        // Distributed aim points on one target. No position, velocity,
        // mass or HP reset when the shared path is retired.
        single.lane=m.offset*scale;
        m.offset={};
        single.members.push_back(std::move(m));
        split.push_back(std::move(single));
    }
}

void Battle::expand(const State& s) {
    std::vector<Packet> split;
    // Resolve the stable member IDs before moving any cohort's members.
    std::map<string,std::pair<Row,double>> incoming;
    for (const auto& p:packets) if (p.interceptor && !p.expanded) {
        const auto target=target_motion(p,s);
        if (target) incoming.emplace(p.target,std::make_pair(*target,member(p.target)->ship.fit.radius));
    }
    for (auto& p:packets) {
        if (!p.missile || p.expanded || p.members.empty()) continue;
        if (p.interceptor && !incoming.count(p.target)) {p.count=0.;continue;}
        const auto& target=p.interceptor?incoming.at(p.target).first:ships.at(p.target).motion(s);
        const auto radius=p.interceptor?incoming.at(p.target).second:ships.at(p.target).fit.radius;
        const auto prior=split.size();
        split_members(p,target,radius,split);
        if (split.size()==prior) continue;
        if (split.size()-prior>1) record(s.time_s,"expand",p.id,p.target,split.size()-prior,p.mass);
        p.count=0.;
    }
    packets.erase(std::remove_if(packets.begin(),packets.end(),[](auto& p){return p.count<=0.;}),packets.end());
    for (auto& p:split) packets.push_back(std::move(p));
    // Point defence may have destroyed the target on this boundary.
    // Resolve IDs after all shared tracks have finished expanding.
    for (auto& p:packets) if (p.interceptor && !member(p.target)) {
        record(s.time_s,"miss",p.id,p.target,p.count,p.miss);
        p.count=0.;
    }
    packets.erase(std::remove_if(packets.begin(),packets.end(),[](auto& p){return p.count<=0.;}),packets.end());
}

void Battle::intercept_missiles(const State& s) {
    struct Beam {Ship *victim,*source;double rate,distance;};
    std::vector<Beam> exposures;
    const Receivers receivers(s,ships);
    // One compact entry per trajectory. Members are erased during point
    // defence, so retain only the packet's address and conservative bounds.
    struct Threat {Vec3 p; double reach; Packet* packet;};
    std::vector<Threat> threats[2];
    double min_threshold[2]={std::numeric_limits<double>::infinity(),std::numeric_limits<double>::infinity()};
    for (auto& p:packets) if (p.missile && !p.members.empty()) {
        auto& limit=min_threshold[!p.blue];
        double extent=0.;
        for (const auto& m:p.members) {
            limit=std::min(limit,m.ship.fit.laser_threshold);
            extent=std::max(extent,length(m.offset));
        }
        threats[!p.blue].push_back({pos(p.motion),extent,&p});
    }
    for (auto& [id,defender]:ships) {
        if (!defender.beam_target.empty()) defender.row_version=version+1;
        defender.beam_rate=0.;
        defender.beam_target.clear();
        if (defender.neutral || !defender.alive() || (!defender.blue&&!enemy_active)) continue;
        const Row& self=defender.motion(s);
        Packet* threat=nullptr;
        std::size_t selected=0;
        double priority=0.,rate=0.,distance=0.;
        const double threshold=min_threshold[defender.blue];
        const double radius=threshold==0.?std::numeric_limits<double>::infinity():
            (defender.fit.pd>threshold?.5*defender.fit.pd_period*std::log2(defender.fit.pd/threshold):0.);
        if (defender.defense!="attack" && defender.fit.pd>threshold) for (const auto& t:threats[defender.blue]) {
            const auto delta=t.p-pos(self);
            const double far=radius+t.reach+1.e-6;
            if (dot(delta,delta)>far*far) continue;
            auto& p=*t.packet;
            if (p.members.empty() || (defender.defense=="self" && p.target!=id)) continue;
            // Only the orbit is shared. A member can cross the threshold or
            // emerge from behind a body before the representative centre.
            const double urgency=(p.target==id?1.4:1.)/(.5+p.eta);
            for (std::size_t i=0;i<p.members.size();++i) {
                const auto& m=p.members[i];
                const double d=length(delta+m.offset);
                const double weight=urgency/(1.+d/15000.);
                if (weight<=priority) continue;
                const double received=laser_rate(defender.fit.pd,d,defender.fit.pd_period,m.ship.fit.laser_threshold);
                if (received<=0. || !can_see(environment,s,pos(self),pos(p.motion)+m.offset)) continue;
                threat=&p;
                selected=i;
                priority=weight;
                rate=received;
                distance=d;
            }
        }
        if (threat) {
            if (auto* blocker=receivers.obstruct(defender,nullptr,
                pos(threat->motion)+threat->members[selected].offset,distance)) {
                distance=length(pos(blocker->motion(s))-pos(self));
                defender.beam_rate=laser_rate(defender.fit.pd,distance,defender.fit.pd_period,blocker->fit.laser_threshold);
                defender.beam_target=blocker->id;
                exposures.push_back({blocker,&defender,defender.beam_rate,distance});
                continue;
            }
            auto& missile=threat->members[selected].ship;
            defender.beam_rate=rate;
            defender.beam_target=missile.id;
            string part=defender.priority;
            if (part=="weakest") {
                part="hull";
                double remaining=missile.hp;
                for (const auto& [key,hp]:missile.health) if (hp<remaining) {part=key; remaining=hp;}
            }
            if (!missile.health.count(part)) part="hull";
            if (missile.damage(tick*rate,part)) {
                ++defender.stats.intercepted;
                record(s.time_s,"pd",id,missile.id,1.,distance);
                record(s.time_s,"detonate",missile.id,part);
                threat->members.erase(threat->members.begin()+selected);
                threat->count=threat->members.size();
            }
        } else {
            if (defender.defense=="self" || defender.target.empty() || defender.fit.lasers.empty()) continue;
            auto& victim=ships.at(defender.target);
            if (!victim.alive()) continue;
            const auto delta=pos(victim.motion(s))-pos(self);

            const auto direction=local(s.orientations_xyzw[defender.slot],unit(delta));
            const double d=length(delta);
            double limit=0.;
            for (const auto& l:defender.fit.lasers) if (l.power>receivers.minimum && angle(l.axis,direction)<=l.arc)
                limit=std::max(limit,receivers.minimum==0.?d:.5*l.period*std::log2(l.power/receivers.minimum));
            if (limit<=0.) continue;
            auto* hit=receivers.obstruct(defender,&victim,pos(victim.motion(s)),limit);
            if (!hit) hit=&victim;
            const double actual=hit==&victim?d:length(pos(hit->motion(s))-pos(self));
            double power=0.;
            for (const auto& laser:defender.fit.lasers) if (angle(laser.axis,direction)<=laser.arc)
                power+=laser_rate(laser.power,actual,laser.period,hit->fit.laser_threshold);
            if (power<=0. || !can_see(environment,s,pos(self),pos(hit->motion(s)))) continue;
            defender.beam_rate=power;
            defender.beam_target=hit->id;
            exposures.push_back({hit,&defender,power,actual});
        }
    }
    // All illuminated ships were alive for the same exposure interval.
    // Roster order cannot suppress a simultaneous return beam.
    for (const auto& e:exposures) hurt(*e.victim,e.source,tick*e.rate,s.time_s,"laser",e.distance);
}

string Battle::deploy_drones(Host& host,const Json& args) {
    const auto ids=recipients(args);
    const auto& type=args.at("craft").string();
    const auto& mission=args.at("mission").string();
    check(mission=="screen" || mission=="strike","无人机任务无效");
    const int count=integer(args.at("count"),1,64);
    check(count*ids.size()+drone_sequence<=max_drones,"单场无人机部署上限为 64 架");
    const auto& target=args.at("target").string();
    check(ships.count(target) && !ships.at(target).neutral && !ships.at(target).blue && ships.at(target).alive(),"无效目标");
    auto next=ships;
    auto seq=drone_sequence;
    auto current=host.state();
    std::vector<BodySpec> additions;
    // Prepare a replacement with the same confirmed history. The public
    // application protocol refreshes the roster atomically on acceptance.
    for (const auto& id:ids) {
        auto& ship=next.at(id);
        auto cargo=ship.cargo(type);
        check(cargo && cargo->craft->drone && cargo->count>=count,"无人机数量不足或型号不匹配");
        check(!ship.queued && current.time_s>=ship.tube_ready && count<=ship.fit.salvo,"弹舱尚未就绪或批量超限");
        const auto& origin=at(current,id);
        const auto dir=unit(pos(at(current,target))-pos(origin));
        for (int i=0;i<count;++i) {
            Ship drone;
            drone.id="UAV-"+std::to_string(serial)+"-"+std::to_string(++seq);
            drone.equip(*cargo->craft);
            drone.name=drone.fit.name+" "+std::to_string(seq);
            drone.carrier=id; drone.blue=true; drone.target=target; drone.mission=mission;
            drone.primary=ship.primary;
            drone.fire_mode="economy";
            const auto slot=offset(i,count,dir,cargo->pitch);
            const auto start=pos(origin)+slot+dir*(ship.fit.radius+drone.fit.radius+2.);
            const auto velocity=vel(origin)+dir*(mission=="screen"?std::min(2.,cargo->eject):cargo->eject);
            additions.push_back(drone.body(row(start,velocity),dir,drone.fit.dry+drone.fit.fuel));
            next.emplace(drone.id,std::move(drone));
        }
        ship.tube_ready=current.time_s+ship.fit.reload;
        cargo->count-=count;
    }
    auto& candidate=host; // OrbitGame supplied an unpublished fork.
    check(current.ids.size()+additions.size()<=4096,"名册容量不足");
    candidate.spawn_many(additions);
    for (const auto& body:additions) {
        const auto& f=next.at(body.id).fit;
        const auto& i=*body.inertia_kg_m2;
        candidate.set_rotation_limits(candidate.handle(body.id),{{i[0]*f.spin,i[1]*f.spin,i[2]*f.spin},{f.turn,f.turn,f.turn},0.});
    }
    auto trial=Host::fork(candidate.checkpoint());
    trial.coast_to(current.time_s+tick);
    for (auto& e:trial.events(0,"contact.begin")) for (auto& id:e.bodies)
        check(ships.count(id) || !next.count(id),"出舱轨道存在接触，请调整时机或数量");
    // Complete only the already flown fraction before changing the roster.
    auto after=candidate.state();
    auto updated_schedule=schedule;
    for (const auto& body:additions) {
        auto& drone=next.at(body.id);
        drone.slot=index(after,drone.id);
        drone.generation=candidate.handle(drone.id).generation;
        updated_schedule.push_back(drone.id);
    }
    const auto reply="{\"deployed\":"+num(count*ids.size())+",\"ids\":"+list(additions,
        [](const auto& body){return quote(body.id);})+"}";
    if (current.time_s>previous.time_s) {
        fly_packets(current);
        for (auto& [id,old]:ships) {
            auto& updated=next.at(id);
            updated.hp=old.hp;
            updated.health=old.health;
            updated.stats=old.stats;
            updated.queued=old.queued;
        }
    }
    previous=std::move(after);
    schedule.swap(updated_schedule);
    drone_sequence=seq;
    ships.swap(next);
    catalog_version=++version;
    record(host.time_s(),"drone",ids.front(),mission,count*ids.size());
    return reply;
}

void Battle::drone_pilot(Host& host,Ship& ship,const State& s) {
    if (environment.horizon(s.time_s)<1.+tick || ship.mission=="manual" || s.time_s<ship.burn_end || s.time_s<ship.next_action) return;
    ship.next_action=s.time_s+3.;
    bool patrol=ship.mission=="screen" && ships.count(ship.carrier) && ships.at(ship.carrier).alive();
    const Row& self=at(s,ship.id);
    const Row& other=at(s,patrol?ship.carrier:ship.target);
    const auto r=pos(other)-pos(self),v=vel(other)-vel(self);
    const double mass=s.mass_kg[index(s,ship.id)];
    const auto& fit=ship.fit;
    const double reserve=remaining_dv(mass,fit.dry,fit.isp);
    if (reserve<2. || fit.thrust<=0.) return;
    auto wanted=patrol?v+unit(r)*((length(r)-850.)/16.):v+unit(r)*std::max(0.,(length(r)-3500.)/60.);
    const double dv=std::min({length(wanted),.65*fit.thrust/mass,reserve*.25});
    if (dv<.5) return;
    orbit::propulsion::Burn order{s.time_s+tick,fit.isp,unit(wanted),{{0.,dv*mass},{1.,dv*mass}}};
    orbit::propulsion::Plan flight(ship.id,fit.dry,mass-fit.dry,{order});
    host.schedule_many({"orbit_combat","drone"},flight.inputs());
    ship.burn_end=s.time_s+tick+1.;
}
} // namespace combat
