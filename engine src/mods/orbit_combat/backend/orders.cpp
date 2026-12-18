#include "battle.hpp"
#include <propulsion.hpp>

namespace combat {
namespace {
constexpr double g0=orbit::propulsion::standard_gravity_m_s2;


void validate_scope(const Ship& ship) {
    check(!ship.neutral && ship.blue && ship.alive(),"只能指挥存活的己方舰船");
}
bool one_of(const string& value,std::initializer_list<const char*> keys) {
    return std::find(keys.begin(),keys.end(),value)!=keys.end();
}
} // namespace

double remaining_dv(double mass,double dry,double isp) {
    return isp*g0*std::log(std::max(1.,mass/dry));
}

std::vector<string> Battle::recipients(const Json& args) const {
    const auto& group=args.at("ships");
    check(group.kind=='a' && !group.array.empty() && group.array.size()<=4096,"请选择己方参战舰船");
    std::vector<string> ids;
    std::set<string> unique;
    for (const auto& row:group.array) {
        const auto& id=row.string();
        check(ships.count(id) && unique.insert(id).second,"舰船不存在或重复");
        validate_scope(ships.at(id));
        ids.push_back(id);
    }
    return ids;
}

string Battle::order(Host& host,const Json& args) {
    const auto& kind=args.at("kind").string();
    if (kind=="pause_rule") {
        auto_pause=boolean(args.at("enabled"));
        return "{}";
    }
    const auto ids=recipients(args);
    const auto t=host.time_s();
    std::map<string,Ship> next;
    std::size_t pending=missiles_in_flight();
    for (const auto& entry:ships) pending+=entry.second.queued;
    for (const auto& id:ids) {
        Ship& s=next.emplace(id,ships.at(id)).first->second;
        if (has(args,"target")) {
            const auto& target=args.at("target").string();
            check(ships.count(target) && !ships.at(target).neutral && !ships.at(target).blue && ships.at(target).alive(),"不能锁定此目标");
            check(!s.queued || !s.queued_missile.empty() || s.target==target,"请先撤销待发导弹");
            s.target=target;
            s.row_version=version+1;
            for (auto& gun:s.guns) {gun.aim={};gun.estimate=0.;gun.next_shot=0.;gun.last_training=t;}
        }
        if (kind=="target") {
            check(has(args,"target"));
        } else if (kind=="guns") {
            const auto& mode=args.at("mode").string();
            check(one_of(mode,{"economy","barrage","single","bearing","hold"}));
            if (mode=="bearing") {
                auto v=vector3(args.at("direction"),1.);
                check(length(v)>1e-5,"射向不能为零");
                s.bearing=unit(v);
            }
            s.battery=has(args,"gun")?args.at("gun").string():"";
            bool found=false;
            for (std::size_t i=0;i<s.guns.size();++i) {
                auto& gun=s.guns[i];
                bool active=s.battery.empty() || s.fit.mounts[i].id==s.battery;
                found|=active && gun.rounds>0;
                gun.aim={};gun.estimate=0.;gun.next_shot=0.;gun.last_training=t;
                gun.state=mode=="hold"||!active?"hold":"tracking";
            }
            check(mode=="hold" || found,"选中舰船缺少炮弹或指定炮塔");
            s.fire_mode=mode;
        } else if (kind=="guard") {
            const auto& type=args.at("craft").string();
            if (!type.empty()) {
                const auto* item=s.cargo(type);
                check(item && item->craft->missile,"请为反导选择弹舱中的导弹");
            }
            s.guard=type;
        } else if (kind=="missiles" || kind=="intercept") {
            int count=integer(args.at("count"),1,64);
            check(!s.queued,"已有待发导弹");
            if (kind=="intercept") {
                check(!has(args,"target"),"反导只接受单枚导弹编号");
                s.queued_missile=args.at("missile").string();
                const auto* threat=member(s.queued_missile);
                check(threat && threat->ship.blue!=s.blue,"请选择仍在飞行的敌方导弹");
            } else {
                check(!s.target.empty() && ships.at(s.target).alive(),"无效目标");
                s.queued_missile.clear();
            }
            s.contact_only=has(args,"contact_only") && boolean(args.at("contact_only"));
            check(t>=s.tube_ready,"弹舱正在准备下一批");
            s.queued_type=args.at("craft").string();
            const auto* item=s.cargo(s.queued_type);
            check(item && item->craft->missile && item->count>=count,"选中的舰船弹型不匹配或导弹不足");
            check(count<=s.fit.salvo,"超过弹舱的批量上限");
            pending+=count;
            check(pending<=missile_limit,"在途导弹已达上限");
            check(!s.queued_type.empty(),"未选择弹舱载荷");
            s.queued=count;
        } else if (kind=="mission") {
            check(s.fit.drone,"请选择无人机");
            check(t>=s.burn_end,"请等待无人机当前推进段结束");
            s.mission=args.at("mode").string();
            check(one_of(s.mission,{"screen","strike","manual"}));
        } else if (kind=="cancel") {
            s.queued=0;
            s.queued_missile.clear();
            s.contact_only=false;
        } else if (kind=="defense") {
            const auto& mode=args.at("mode").string();
            check(one_of(mode,{"screen","self","attack"}));
            s.defense=mode;
            if (has(args,"priority")) {
                s.priority=args.at("priority").string();
                check(one_of(s.priority,{"seeker","drive","warhead","hull","weakest"}));
            }
        } else throw Refusal("未知命令");
    }
    for (auto& [id,replacement]:next) ships.at(id)=std::move(replacement);
    ++version;
    record(t,"order",ids.front(),kind,ids.size());
    return "{\"accepted\":"+num(ids.size())+"}";
}

} // namespace combat
