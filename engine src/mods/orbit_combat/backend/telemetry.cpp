#include "battle.hpp"

namespace combat {
namespace {
string describe_stats(const Stats& x) {
    return "{\"rounds\":"+num(x.fired)+",\"salvos\":"+num(x.salvos)+",\"launched\":"+num(x.launched)+
        ",\"hits\":"+num(x.hits)+",\"pd\":"+num(x.intercepted)+",\"blocked\":"+num(x.blocked)+
        ",\"bursts\":"+num(x.bursts)+",\"fragments\":"+num(x.fragments)+",\"fragment_hits\":"+num(x.fragment_hits)+
        ",\"interceptors\":"+num(x.interceptors)+",\"missile_kills\":"+num(x.missile_kills)+
        ",\"friendly_hp\":"+num(x.friendly)+",\"neutral_hp\":"+num(x.neutral)+
        ",\"expected\":"+num(x.expected)+",\"damage\":"+num(x.damage)+"}";
}
string describe_entry(const Entry& e) {
    return "{\"seq\":"+num(e.serial)+",\"time_s\":"+num(e.time)+",\"kind\":"+quote(e.kind)+
        ",\"source\":"+quote(e.source)+",\"target\":"+quote(e.target)+
        ",\"amount\":"+num(e.amount)+",\"detail\":"+num(e.detail)+"}";
}
string describe_packet(const Packet& p,const string& inspected) {
    string out="{\"id\":"+quote(p.id)+",\"owner\":"+quote(p.owner)+",\"target\":"+quote(p.target)+
        ",\"phase\":"+quote(p.phase)+",\"missile\":"+flag(p.missile)+",\"blue\":"+flag(p.blue)+
        ",\"created_s\":"+num(p.created)+",\"count\":"+num(p.count)+",\"row\":"+list(p.motion,num)+
        ",\"eta_s\":"+num(p.eta);
    if (p.missile) {
        const auto& fit=p.members.at(0).ship.fit;
        out+=",\"dv_m_s\":"+num(remaining_dv(p.mass,fit.dry,fit.isp))+",\"miss_m\":"+num(p.miss)+
            ",\"interceptor\":"+flag(p.interceptor)+",\"fuse_m\":"+num(fuse_range(p))+
            ",\"fragments\":"+num(fit.warhead.fragments)+",\"fragment_damage_hp\":"+num(fit.warhead.fragment_damage)+
            ",\"fuel_kg\":"+num(p.mass-fit.dry)+",\"expanded\":"+flag(p.expanded)+
            ",\"type\":"+quote(fit.id)+",\"length_m\":"+num(fit.size[2])+
            ",\"members\":"+list(p.members,[](const Member& m){
                return "{\"id\":"+quote(m.ship.id)+",\"hp\":"+num(m.ship.hp)+",\"offset_m\":"+xyz(m.offset)+
                    ",\"parts\":"+list(m.ship.health,[](const auto& part){
                         return "{\"id\":"+quote(part.first)+",\"hp\":"+num(part.second)+"}";
                    })+"}";
            });
    }
    else {
        out+=",\"cloud_m\":"+list(p.spread.columns(),xyz)+",\"emitted\":"+num(p.emitted)+
            ",\"footprints\":"+num(p.covered.size());
        if (p.id==inspected && p.covered.size()<=96)
            out+=",\"shadows\":"+list(p.covered.shapes,[](const Footprint& f) {
                return "["+xyz(f.u)+","+xyz(f.v)+","+num(f.x)+","+num(f.y)+","+num(f.a)+","+num(f.b)+"]";
            });
    }
    return out+"}";
}
string describe_ship(const Ship& v,const State& s) {
    const auto idx=v.slot;
    const double mass=s.mass_kg[idx];
    auto mounts=list(v.fit.mounts,[&](const Mount& m) {
        const auto& g=v.guns.at(&m-v.fit.mounts.data());
        const Vec3 aim=local(s.orientations_xyzw[idx],g.aim.aim);
        return "{\"id\":"+quote(m.id)+",\"arc_deg\":"+num(m.arc/rad)+",\"position_m\":"+xyz(m.position)+
            ",\"offset_deg\":"+num(angle(m.axis,aim)/rad)+",\"slew_deg\":"+num(angle(g.pointing,aim)/rad)+
            ",\"state\":"+quote(g.state)+",\"aim\":"+xyz(g.aim.aim)+",\"flight_s\":"+num(g.aim.seconds)+
            ",\"speed_m_s\":"+num(m.speed)+",\"estimate\":"+num(g.estimate)+",\"rounds\":"+num(g.rounds)+
            ",\"reload_s\":"+num(std::max(0.,g.loaded-s.time_s))+",\"axis\":"+xyz(rotate(s.orientations_xyzw[idx],m.axis))+
            ",\"pointing\":"+xyz(rotate(s.orientations_xyzw[idx],g.pointing))+"}";
    });
    const auto cargo=list(v.fit.cargo,[](const Cargo& entry){
        return "{\"id\":"+quote(entry.craft->id)+",\"name\":"+quote(entry.craft->name)+
            ",\"proximity_m\":"+num(entry.craft->warhead.proximity)+",\"intercept_proximity_m\":"+num(entry.craft->warhead.intercept_proximity)+
            ",\"fragments\":"+num(entry.craft->warhead.fragments)+",\"fragment_damage_hp\":"+num(entry.craft->warhead.fragment_damage)+
            ",\"drone\":"+flag(entry.craft->drone)+",\"count\":"+num(entry.count)+"}";
    });
    return "{\"id\":"+quote(v.id)+",\"name\":"+quote(v.name)+",\"blue\":"+flag(v.blue)+
        ",\"class_name\":"+quote(v.fit.name)+",\"size_m\":"+xyz(v.fit.size)+",\"hp\":"+num(v.hp)+",\"max_hp\":"+num(v.fit.hp)+
        ",\"fuel_kg\":"+num(mass-v.fit.dry)+",\"fuel_spent_kg\":"+num(v.fit.dry+v.fit.fuel-mass)+
        ",\"dv_m_s\":"+num(remaining_dv(mass,v.fit.dry,v.fit.isp))+
        ",\"max_accel\":"+num(v.fit.thrust/mass)+",\"burn_end_s\":"+num(v.burn_end)+
        ",\"target\":"+quote(v.target)+",\"rounds\":"+num(v.rounds())+",\"missiles\":"+num(v.stored(false))+
        ",\"drones\":"+num(v.stored(true))+",\"cargo\":"+cargo+",\"salvo_limit\":"+num(v.fit.salvo)+
        ",\"capacity\":"+num(v.fit.capacity)+",\"queued\":"+num(v.queued)+",\"drone\":"+flag(v.fit.drone)+
        ",\"guard\":"+quote(v.guard)+",\"queued_missile\":"+quote(v.queued_missile)+
        ",\"carrier\":"+quote(v.carrier)+",\"mission\":"+quote(v.mission)+
        ",\"laser_threshold_hp_s\":"+num(v.fit.laser_threshold)+",\"laser_hp_s\":"+num(v.beam_rate)+
        ",\"laser_target\":"+quote(v.beam_target)+",\"tubes_s\":"+num(std::max(0.,v.tube_ready-s.time_s))+
        ",\"defense\":"+quote(v.defense)+",\"guns\":"+quote(v.fire_mode)+",\"primary\":"+quote(v.primary)+
        ",\"priority\":"+quote(v.priority)+",\"mounts\":"+mounts+
        ",\"stats\":"+describe_stats(v.stats)+"}";
}
} // namespace

string Catalog::describe() const {
    return "{\"protocol\":2,\"classes\":"+list(classes,describe_loadout)+"}";
}

string Battle::status(const State& s,const Json& args) const {
    std::set<string> detail;
    if (has(args,"detail")) {
        const auto& selection=args.at("detail");
        check(selection.kind=='a' && selection.array.size()<=16);
        for (const auto& id:selection.array)
            if (ships.count(id.string()) && !ships.at(id.string()).neutral) detail.insert(id.string());
    }
    const auto since=has(args,"since")?bounded(args.at("since"),0.,9.e15):0.;
    const auto inspected=has(args,"packet")?args.at("packet").string():string{};
    // The client must own a complete baseline in this sortie and catalog.
    // Revisions are per-row high-water marks, so skipped deltas need no log.
    const double base=has(args,"rows_since")?bounded(args.at("rows_since"),0.,9.e15):0.;
    const bool delta=base>=catalog_version && base<=version && std::floor(base)==base &&
        has(args,"sortie") && args.at("sortie").numeric()==double(serial);
    std::vector<Entry> latest;
    for (const auto& e:history) if (e.serial>since) latest.push_back(e);
    int blue=0,red=0;
    Stats stats;
    // Detailed weapons and payloads are sent only for inspected participants.
    std::vector<const Ship*> participants,collateral;
    for (const auto& [_,ship]:ships) {
        if (ship.neutral) {
            if (ship.hp<ship.fit.hp) collateral.push_back(&ship);
            continue;
        }
        const auto& v=ship;
        if (!delta || v.row_version>base) participants.push_back(&v);
        if (v.alive()) ++(v.blue?blue:red);
        stats.fired+=v.stats.fired;stats.launched+=v.stats.launched;stats.salvos+=v.stats.salvos;
        stats.damage+=v.stats.damage;stats.hits+=v.stats.hits;stats.intercepted+=v.stats.intercepted;
        stats.blocked+=v.stats.blocked;
        stats.bursts+=v.stats.bursts;stats.fragments+=v.stats.fragments;stats.fragment_hits+=v.stats.fragment_hits;
        stats.interceptors+=v.stats.interceptors;stats.missile_kills+=v.stats.missile_kills;
        stats.friendly+=v.stats.friendly;
        stats.neutral+=v.stats.neutral;
        stats.expected+=v.stats.expected;
    }
    const auto losses=list(collateral,[](const Ship* v) {
        return "["+quote(v->id)+","+num(v->generation)+","+num(v->hp)+","+num(v->fit.hp)+"]";
    });
    string rows=list(participants,[&](const Ship* item) {
        const auto& v=*item;
        return "["+quote(v.id)+","+num(v.generation)+","+flag(v.blue)+","+num(v.hp)+","+num(v.fit.hp)+
               ","+quote(v.target)+","+num(v.beam_rate)+","+quote(v.beam_target)+"]";
    });
    return "{\"protocol\":2,\"active\":true,\"sortie\":"+num(serial)+",\"version\":"+num(version)+
        ",\"rows_since\":"+num(delta?base:0.)+",\"participants\":"+num(schedule.size())+
        ",\"t\":"+num(s.time_s)+",\"packet_time_s\":"+num(previous.time_s)+
        ",\"auto_pause\":"+flag(auto_pause)+",\"blue\":"+num(blue)+",\"red\":"+num(red)+
        ",\"evaluations\":"+num(evaluations)+",\"stats\":"+describe_stats(stats)+
        ",\"result\":"+quote(result)+",\"reason\":"+quote(reason)+",\"rows\":"+rows+
        ",\"collateral\":"+losses+",\"ships\":"+list(detail,[&](const string& id){return describe_ship(ships.at(id),s);})+
        ",\"packets\":"+list(packets,[&](const auto& p){return describe_packet(p,inspected);})+
        ",\"shells\":"+list(shells,[&](const Shell& cloud) {
            return "{\"id\":"+quote(cloud.id)+",\"missile\":"+quote(cloud.missile)+",\"owner\":"+quote(cloud.owner)+
                ",\"created_s\":"+num(cloud.epoch)+",\"row\":"+list(cloud.motion,num)+
                ",\"radius_m\":"+num(cloud.radius(previous.time_s))+",\"speed_m_s\":"+num(cloud.speed)+
                ",\"range_m\":"+num(cloud.range)+",\"remaining\":"+num(cloud.remaining)+"}";
        })+
        ",\"packet_limit\":"+num(packet_limit)+
        ",\"missile_limit\":"+num(missile_limit)+",\"missiles_in_flight\":"+num(missiles_in_flight())+
        ",\"events\":"+list(latest,describe_entry)+"}";
}

string Battle::solution(const State& s,const Json& args) const {
    const auto& shooter=ships.at(args.at("ship").string());
    const auto& target=ships.at(args.at("target").string());
    check(!shooter.neutral && !target.neutral && shooter.alive() && target.alive() && shooter.blue && !target.blue);
    const auto& guns=shooter.fit.mounts;
    check(!guns.empty(),"舰船没有火炮");
    auto it=guns.begin();
    if (has(args,"gun")) {
        it=std::find_if(guns.begin(),guns.end(),[&](const auto& m){return m.id==args.at("gun").string();});
        check(it!=guns.end(),"炮塔不存在");
    }
    const auto& mount=*it;
    const auto& turret=shooter.guns.at(static_cast<std::size_t>(it-guns.begin()));
    const auto from=muzzle(shooter,mount,s);
    const double speed=mount.speed;
    const double span=environment.horizon(s.time_s,has(args,"horizon_s")?bounded(args.at("horizon_s"),.001,3600.):900.);
    check(span>1.e-5,"星历已到终点");
    const bool bearing=has(args,"direction");
    Solution aim;
    if (bearing) {
        auto direction=vector3(args.at("direction"),1.);
        check(length(direction)>.001);
        aim={true,unit(direction),{},span,0.,speed};
    } else aim=intercept(environment,s,{shooter.primary,target.id,from,speed},span);
    if (!aim.valid) return "{\"valid\":false,\"horizon_s\":"+num(span)+"}";
    auto bodies=environment.bodies(s);
    bodies.push_back(particle("shot",row(pos(from),vel(from)+aim.aim*speed)));
    bodies.push_back(particle("track",at(s,target.id)));
    orbit::World w(environment.interval(s.time_s,span),bodies);
    string path="[",track="[";
    for (int i=0;i<=36;++i) {
        w.advance_to(s.time_s+aim.seconds*(i/36.));
        const auto frame=w.state();
        if (i) {path+=',';track+=',';}
        path+=xyz(pos(at(frame,"shot"))-pos(from));
        track+=xyz(pos(at(frame,"track"))-pos(from));
    }
    const auto end=w.state();
    const auto miss=length(pos(at(end,"shot"))-pos(at(end,"track")));
    const auto projection=forecast_cloud(environment,shooter,mount,target,s,aim);
    return "{\"valid\":true,\"bearing\":"+flag(bearing)+",\"time_s\":"+num(s.time_s)+",\"ship\":"+quote(shooter.id)+
        ",\"target\":"+quote(target.id)+",\"flight_s\":"+num(aim.seconds)+",\"miss_m\":"+num(miss)+
        ",\"speed_m_s\":"+num(speed)+",\"aim\":"+xyz(aim.aim)+",\"sigma_m\":["+num(projection.major)+
        ","+num(projection.minor)+"],\"area_m2\":"+num(projection.area)+",\"p\":"+num(projection.fraction)+
        ",\"expected\":"+num(projection.fraction*std::min(turret.rounds,mount.burst))+
        ",\"origin_m\":"+xyz(pos(from))+",\"gun\":"+quote(mount.id)+
        ",\"traverse_s\":"+num(angle(turret.pointing,local(s.orientations_xyzw[index(s,shooter.id)],aim.aim))/mount.slew)+
        ",\"in_arc\":"+flag(angle(mount.axis,local(s.orientations_xyzw[index(s,shooter.id)],aim.aim))<=mount.arc)+
        ",\"axis1\":"+xyz(projection.axis1)+",\"axis2\":"+xyz(projection.axis2)+
        ",\"path\":"+path+"],\"track\":"+track+"]}";
}

} // namespace combat
