#include "battle.hpp"

namespace combat {
std::unique_ptr<Battle> Battle::branch() const {
    // The sweep helper owns no authoritative data. A new fork starts with
    // empty scratch colliders just as it would at the next sweep.
    auto copy=std::make_unique<Battle>(environment,serial);
    copy->event_sequence=event_sequence;
    copy->packet_sequence=packet_sequence;
    copy->version=version;
    copy->catalog_version=catalog_version;
    copy->auto_pause=auto_pause;copy->alert=alert;copy->enemy_active=enemy_active;copy->all=all;
    copy->assist=assist;
    copy->first_launch=first_launch;copy->first_harm=first_harm;
    copy->ticks=ticks;copy->missile_sequence=missile_sequence;copy->drone_sequence=drone_sequence;
    copy->start=start;copy->previous=previous;copy->ships=ships;copy->packets=packets;
    copy->shells=shells;
    copy->history=history;copy->schedule=schedule;copy->turn=turn;copy->evaluations=evaluations;
    return copy;
}

void Battle::record(double t,const string& kind,const string& source,const string& target,double amount,double detail) {
    if (history.size()==96) history.pop_front();
    history.push_back({++event_sequence,t,kind,source,target,amount,detail});
}
void Battle::hurt(Ship& victim,Ship* shooter,double amount,double t,const string& kind,double detail) {
    if (!victim.alive() || amount<=0.) return;
    amount=std::min(amount,victim.hp);
    victim.damage(amount,"hull");
    victim.row_version=version+1;
    if (shooter) {
        shooter->stats.damage+=amount;
        if (victim.neutral) shooter->stats.neutral+=amount;
        else if (victim.blue==shooter->blue) shooter->stats.friendly+=amount;
        if ((victim.neutral || victim.blue==shooter->blue) && victim.hp+amount>=victim.fit.hp)
            record(t,victim.neutral?"neutral":"friendly",shooter->id,victim.id,amount);
    }
    if (!first_harm && !victim.neutral && victim.blue && amount>1.) {alert=true; first_harm=true;}
    if ((kind!="laser" && (kind!="cloud" || amount>=.01)) || victim.hp==0.)
        record(t,kind,shooter?shooter->id:"",victim.id,amount,detail);
    if (!victim.alive()) {
        victim.queued=0;
        record(t,"kill",shooter?shooter->id:"",victim.id);
        if (!victim.fit.missile) alert=true;
    }
}

void Battle::designate(Ship& ship,const State& s) {
    const auto p=pos(ship.motion(s));
    ship.target.clear();
    double best=1.e99;
    for (const auto& [id,other]:ships) {
        if (other.neutral || !other.alive() || other.blue==ship.blue) continue;
        const auto delta=pos(other.motion(s))-p;
        const double rank=dot(delta,delta)+(other.primary!=ship.primary?1e30:0.);
        if (rank<best) {ship.target=id; best=rank;}
    }
}

void Battle::tick_weapons(Host& host,const State& s) {
    if (environment.horizon(s.time_s)<=1.e-6) return;
    // Visit every participant for threats, cooldowns and pending orders.
    // Expensive autonomous solutions are spread in stable round-robin order.
    std::size_t available=missile_limit-missiles_in_flight();
    std::size_t blue=0,red=0;
    for (const auto& p:packets) if (p.missile) (p.blue?blue:red)+=p.members.size();
    std::vector<Sight> launches;
    std::vector<Ship*> manual;
    std::optional<State> observations;
    std::map<string,const Member*> incoming;
    std::set<string> engaged;
    for (const auto& p:packets) if (p.interceptor) engaged.insert(p.target);
    for (const auto& p:packets) if (p.missile && !p.interceptor) {
        const auto& hull=ships.at(p.target);
        if (hull.guard.empty() || hull.blue==p.blue) continue;
        for (const auto& m:p.members) if (m.ship.alive() && !engaged.count(m.ship.id)) {
            incoming.emplace(p.target,&m);
            break;
        }
    }
    const auto sight=[&](const Ship& ship,const Cargo& item) {
        if (ship.queued_missile.empty()) {
            launches.push_back({ship.primary,ship.target,ship.motion(s),item.eject});
            return;
        }
        const Packet* path=nullptr;
        const auto* threat=member(ship.queued_missile,&path);
        if (!threat) throw std::logic_error("Lost intercept observation");
        if (!observations) observations=s;
        auto& obs=*observations;
        if (std::find(obs.ids.begin(),obs.ids.end(),ship.queued_missile)==obs.ids.end()) {
            obs.ids.push_back(ship.queued_missile);
            obs.rows.push_back(row(pos(path->motion)+threat->offset,vel(path->motion)));
        }
        launches.push_back({ship.primary,ship.queued_missile,ship.motion(s),item.eject});
    };
    for (auto& [id,ship]:ships) {
        if (ship.neutral || !ship.alive() || (!ship.blue&&!enemy_active)) continue;
        if (!ship.target.empty() && !ships.at(ship.target).alive()) {
            if (ship.queued && ship.queued_missile.empty()) {
                record(s.time_s,"cancel",id,ship.target,ship.queued);
                ship.queued=0;
                ship.contact_only=false;
            }
            if (ship.fire_mode=="single") ship.fire_mode="hold";
            for (auto& gun:ship.guns) {gun.aim={};gun.next_shot=0.;}
            designate(ship,s);
            ship.row_version=version+1;
        }
        if (ship.fit.drone && !ship.target.empty()) drone_pilot(host,ship,s);
        if (ship.queued && !ship.queued_missile.empty() && !member(ship.queued_missile)) {
            record(s.time_s,"cancel",id,ship.queued_missile,ship.queued);
            ship.queued=0;
            ship.queued_missile.clear();
            ship.contact_only=false;
        }
        if (ship.blue && ship.queued && available>=std::size_t(ship.queued)) {
            available-=ship.queued;
            blue+=ship.queued;
            const auto* item=ship.cargo(ship.queued_type);
            if (!item) throw std::logic_error("Unknown bay payload");
            sight(ship,*item);
            manual.push_back(&ship);
        }
    }
    const auto count=schedule.size();
    std::size_t budget=48;
    std::vector<Ship*> batteries;
    struct Release {std::size_t index; const Cargo* item;};
    // Reserve accepted manual orders first. Defensive fire consumes the
    // same bay inventory, cooldown and automatic flight budget as strikes.
    for (const auto& [id,threat]:incoming) {
        auto& ship=ships.at(id);
        auto& side=ship.blue?blue:red;
        if (!ship.alive() || ship.neutral || (!ship.blue&&!enemy_active) || !available ||
            side>=automated_per_side || ship.queued || s.time_s<ship.tube_ready) continue;
        auto* item=ship.cargo(ship.guard);
        if (!item || !item->count) continue;
        ship.queued_missile=threat->ship.id;
        ship.queued_type=item->craft->id;
        ship.queued=1;
        ship.contact_only=false;
        sight(ship,*item);
        manual.push_back(&ship);
        ++side;
        --available;
    }
    std::array<Release,48> automated{};
    std::vector<Ship*> pending;
    pending.reserve(count);
    batteries.reserve(48);
    for (std::size_t i=0;i<count;++i) {
        auto& ship=ships.at(schedule[(turn+i)%count]);
        pending.push_back(&ship);
        if (!ship.alive() || (!ship.blue&&!enemy_active)) continue;
        if (i<48 && (!ship.blue || assist) && available && (ship.blue?blue:red)<automated_per_side &&
            !ship.target.empty() && !ship.queued && s.time_s>=std::max(ship.tube_ready,ship.next_action)) {
            for (const auto& item:ship.fit.cargo) if (item.count && item.craft->missile) {
                automated[i]={launches.size(),&item};
                sight(ship,item);
                break;
            }
        }
        if (ship.fire_mode=="economy") {
            if (!budget) continue;
            --budget;
        }
        batteries.push_back(&ship);
    }
    // Forecast against one frame, then publish actual launches in the
    // original schedule order, including interleaved bay operations.
    const auto solutions=aim_guns(batteries,observations?*observations:s,std::move(launches));
    for (std::size_t i=0;i<manual.size();++i)
        if (!fire_missiles(*manual[i],s,solutions[i],false)) throw std::logic_error("Manual bay unavailable");
    auto next=batteries.begin();
    for (std::size_t i=0;i<count;++i) {
        auto& ship=*pending[i];
        if (!ship.alive() || (!ship.blue&&!enemy_active)) continue;
        auto& side=ship.blue?blue:red;
        // Reserve room for a manual response. Never consume a team's entire
        // tracking capacity with automated, potentially very long coasts.
        if (i<automated.size() && automated[i].item && available && side<automated_per_side) {
            const auto& item=*automated[i].item;
            ship.queued=std::min({item.count,ship.fit.salvo,4});
            ship.queued_type=item.craft->id;
            const auto batch=std::size_t(ship.queued);
            if (available>=batch && side+batch<=automated_per_side &&
                fire_missiles(ship,s,solutions[automated[i].index],true)) {
                available-=batch;
                side+=batch;
            } else {
                ship.queued=0;
                ship.next_action=s.time_s+8.;
            }
        }
        if (next==batteries.end() || *next!=&ship) continue;
        ++next;
        ++evaluations;
        fire_gun(ship,s);
    }
    turn=(turn+std::min<std::size_t>(48,count))%count;
    intercept_missiles(s);
    for (auto& [_,v]:ships) if (!v.beam_target.empty()) v.row_version=version+1;
    expand(s);
}

void Battle::evaluate(double t) {
    bool blue=false,red=false;
    for (const auto& [_,ship]:ships) if (!ship.neutral && ship.alive() && !ship.fit.drone)
        (ship.blue?blue:red)=true;
    if (blue && red) return;
    if (!shells.empty()) return;
    if (blue || red) {
        for (const auto& p:packets) if (p.blue!=blue &&
            (p.missile || (!p.target.empty() && !p.passed.count(p.target) && p.eta>0.))) return;
    }
    result=blue?"victory":red?"defeat":"draw";
    reason=blue?"敌方主舰全部失能":red?"己方主舰全部失能":"双方主舰均失能";
    record(t,"end");
}

bool Battle::observe(Host& host,std::uint64_t after,bool boundary) {
    if (!result.empty()) return false;
    bool changed=false;
    for (const auto& e:host.events(after,"contact.begin")) {
        for (const auto& id:e.bodies) if (ships.count(id)) {
            changed=true;
            auto& victim=ships.at(id);
            hurt(victim,nullptr,victim.hp,e.time_s,"collision");
        }
    }
    if (!boundary) {
        if (changed) ++version;
        return false;
    }
    auto s=host.state();
    fly_packets(s);
    ++ticks;
    tick_weapons(host,s);
    evaluate(s.time_s);
    previous=std::move(s);
    ++version;
    const bool stop=auto_pause && (alert || !result.empty());
    alert=false;
    return stop;
}
} // namespace combat
