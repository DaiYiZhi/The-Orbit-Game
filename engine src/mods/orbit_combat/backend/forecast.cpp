#include "battle.hpp"
#include <chrono>

namespace combat {
namespace {
// Only copy the dependency chain of the selected round. Each member keeps
// its real lane until separation. All targets are observations, never orders.
struct Follow {
    Packet packet;
    string id;
    double radius;
    const Member& selected() const {
        for (const auto& m:packet.members) if (m.ship.id==id) return m;
        throw std::logic_error("Missing predicted missile");
    }
    Row motion() const {
        return row(pos(packet.motion)+selected().offset,vel(packet.motion));
    }
    void expand(const Row& target) {
        if (packet.expanded) return;
        std::vector<Packet> split;
        split_members(packet,target,radius,split);
        for (auto& m:split) if (m.id==id) {
            packet=std::move(m);
            return;
        }
    }
};
} // namespace

string Battle::predict_missile(const State& s,const Json& args) const {
    const auto& id=args.at("missile").string();
    const double span=bounded(args.at("horizon_s"),.01,120.);
    check(args.at("version").numeric()==double(version),"弹群状态已变化，请刷新预测");
    std::vector<Follow> chain;
    string next=id;
    for (;;) {
        const Packet* path=nullptr;
        const auto* current=member(next,&path);
        check(current && chain.size()<missile_limit,"所选导弹或追踪对象已离场");
        chain.push_back({*path,next,0.});
        next=path->target;
        if (!path->interceptor) break;
    }
    const auto& target=ships.at(next);
    check(target.alive(),"追踪对象已失能");
    const auto primary=chain.front().selected().ship.primary;
    for (std::size_t i=0;i<chain.size();++i)
        chain[i].radius=i+1<chain.size()?chain[i+1].selected().ship.fit.radius:target.fit.radius;
    const auto begin=previous.time_s;
    const double finish=begin+environment.horizon(begin,s.time_s-begin+span);
    check(finish>s.time_s,"星历已到终点");
    State frame;
    frame.time_s=begin;
    for (const auto& source:environment.sources) {
        frame.ids.push_back(source.id);
        frame.rows.push_back(at(previous,source.id));
    }
    frame.ids.push_back(next);
    frame.rows.push_back(target.motion(previous));
    auto goal=[&](std::size_t i) {
        return i+1<chain.size()?chain[i+1].motion():at(frame,next);
    };
    const auto center=pos(at(frame,primary));
    const auto origin=pos(chain.front().motion());
    const auto deadline=std::chrono::steady_clock::now()+std::chrono::milliseconds(750);
    std::vector<Vec3> path,reference;
    std::vector<double> times;
    double closest=1.e100,eta=0.;
    const auto append=[&]() {
        auto focus=pos(at(frame,primary))-center;
        const auto rocket=pos(chain.front().motion()),aim=pos(goal(0));
        path.push_back(rocket-origin-focus);
        reference.push_back(aim-origin-focus);
        times.push_back(frame.time_s-begin);
    };
    append();
    string reason="horizon";
    string shell_estimate;
    double boundary=start+double(ticks+1)*tick;
    const auto stride=std::max(1,int(std::ceil((finish-begin)/(128.*tick))));
    for (int step=1;frame.time_s<finish;++step) {
        if (step>1 && std::chrono::steady_clock::now()>=deadline) {reason="budget";break;}
        const auto end=std::min(boundary,finish),dt=end-frame.time_s;
        if (!(dt>0.)) throw std::logic_error("Missile prediction epoch changed");
        boundary+=tick;
        auto bodies=environment.bodies(frame);
        bodies.push_back(particle(next,at(frame,next)));
        std::vector<orbit::Input> inputs;
        const auto p0=pos(chain.front().motion()),c0=pos(at(frame,primary)),g0=pos(goal(0));
        const auto v0=vel(chain.front().motion()),v1=vel(goal(0)),vc=vel(at(frame,primary));
        const auto r0=g0-p0;
        const auto mass0=chain.front().packet.mass;
        for (std::size_t i=0;i<chain.size();++i) {
            auto& m=chain[i].packet;
            auto body=particle(m.id,m.motion,m.mass);
            bodies.push_back(std::move(body));
            guide(environment,m,frame,goal(i),inputs,dt);
        }
        orbit::World trial(environment.interval(frame.time_s,dt),std::move(bodies));
        trial.schedule_many(inputs);
        trial.advance_to(end);
        frame=trial.state();
        for (auto& item:chain) {
            auto& m=item.packet;
            const auto idx=index(frame,m.id);
            m.motion=frame.rows[idx];
            m.mass=frame.mass_kg[idx];
        }
        const auto r1=pos(goal(0))-pos(chain.front().motion()),delta=r1-r0;
        const auto fuse=fuse_crossing(r0,delta,fuse_range(chain.front().packet));
        const auto u=std::clamp(closest_time(r0,delta),0.,fuse.value_or(1.));
        const auto miss=length(r0+delta*u);
        if (miss<closest) {closest=miss;eta=end-begin-(1.-u)*dt;}
        if (fuse) {
            const auto k=*fuse;
            const auto shift=c0-center+(pos(at(frame,primary))-c0)*k;
            path.push_back(p0-origin+(pos(chain.front().motion())-p0)*k-shift);
            reference.push_back(g0-origin+(pos(goal(0))-g0)*k-shift);
            times.push_back(end-begin-(1.-k)*dt);
            // Pair-only, short-range forecast. Compare the actual angular
            // dose with the moving ellipsoid, never with a filled volume.
            const auto& w=chain.front().selected().ship.fit.warhead;
            const auto missile_v=v0+(vel(chain.front().motion())-v0)*k;
            const auto target_v=v1+(vel(goal(0))-v1)*k;
            const auto primary_v=vc+(vel(at(frame,primary))-vc)*k;
            const auto& hull=chain.size()>1?chain[1].selected().ship:target;
            const auto pose=chain.size()>1?align(bow,unit(pos(goal(1))-pos(goal(0)))):
                previous.orientations_xyzw[target.slot];
            Shell shell;
            shell.emitted=w.fragments;
            shell.speed=w.fragment_speed;
            shell.power=w.fragment_damage;
            shell.range=w.range;
            shell.seed();
            const double duration=std::min(shell.end(),std::max(0.,finish-begin-times.back()));
            const auto doses=sweep_shell(shell,0.,duration,
                {{r0+delta*k,(target_v-missile_v)*duration,hull.fit.size,pose,0}});
            double count=0.,loss=0.,arrival=-1.;
            for (const auto& dose:doses) {
                count+=dose.fragments;
                loss+=dose.damage;
                if (arrival<0. || arrival>dose.time) arrival=dose.time;
            }
            const double when=arrival>=0.?arrival:duration;
            shell_estimate=",\"shell\":{\"delay_s\":"+num(arrival)+",\"expected\":"+num(count)+
                ",\"damage_hp\":"+num(loss)+",\"radius_m\":"+num(shell.radius(when))+
                ",\"center_m\":"+xyz(path.back()+(missile_v-primary_v)*when)+
                ",\"receiver_m\":"+xyz(reference.back()+(target_v-primary_v)*when)+
                ",\"truncated\":"+flag(duration<shell.end())+"}";
            chain.front().packet.mass=mass0+(chain.front().packet.mass-mass0)*k;
            reason="fuse";
            break;
        }
        for (std::size_t i=0;i<chain.size();++i) chain[i].expand(goal(i));
        if (dot(r1,delta)>0. && (chain.front().packet.phase=="terminal" ||
                chain.front().packet.phase=="coast")) reason="pass";
        if (step%stride==0 || end==finish || reason!="horizon") append();
        if (reason!="horizon") break;
    }
    if (reason!="fuse" && times.back()!=frame.time_s-begin) append();
    return "{\"missile\":"+quote(id)+",\"sortie\":"+num(serial)+",\"version\":"+num(version)+
        ",\"time_s\":"+num(s.time_s)+",\"epoch_s\":"+num(begin)+",\"origin_m\":"+xyz(origin)+
        ",\"primary\":"+quote(primary)+",\"reason\":"+quote(reason)+",\"flight_s\":"+num(times.back())+
        ",\"closest_m\":"+num(closest)+",\"closest_s\":"+num(eta)+",\"times_s\":"+list(times,num)+
        ",\"path\":"+list(path,xyz)+",\"target_path\":"+list(reference,xyz)+
        ",\"fuel_kg\":"+num(chain.front().packet.mass-chain.front().selected().ship.fit.dry)+shell_estimate+"}";
}
} // namespace combat
