#include "battle.hpp"
#include <fstream>

namespace combat {

namespace {
Json resource(const std::filesystem::path& path) {
    std::ifstream in(path,std::ios::binary);
    check(in.good(),"缺少战斗资源");
    string raw{std::istreambuf_iterator<char>(in),std::istreambuf_iterator<char>()};
    return JsonParser(raw).parse();
}
} // namespace

Catalog::Catalog(const std::filesystem::path& assets) {
    const auto data=resource(assets/"catalog.json");
    check(data.at("schema").string()=="orbit_combat.catalog.v2");
    std::set<string> registered;
    for (const auto& item:data.at("classes").array) {
        const string& id=item.string();
        check(!id.empty() && id.find_first_not_of("abcdefghijklmnopqrstuvwxyz0123456789_-")==string::npos &&
              registered.insert(id).second,"舰型标识无效或重复");
        auto fit=read_design(resource(assets/"ships"/(id+".json")));
        check(fit.id==id && !fit.missile && !fit.drone);
        classes.push_back(std::move(fit));
    }
    check(!classes.empty());
}

const Loadout& Catalog::type(const string& id) const {
    for (const auto& c:classes) if (c.id==id) return c;
    throw Refusal("未知舰型");
}
Loadout Catalog::customize(const Json& args) const {
    if (has(args,"design")) {
        const auto& j=args.at("design");
        if (j.at("schema").string()=="the_orbit_game.ship-type.v2")
            return from_designer(type(args.at("class").string()),j);
        return read_design(j);
    }
    return type(args.at("class").string());
}

namespace {
orbit::WorldSpec contact_spec(const orbit::WorldSpec& flight) {
    orbit::WorldSpec contact;
    contact.contacts=true;
    contact.jolt_executable=flight.jolt_executable;
    return contact;
}
} // namespace

Battle::Battle(Environment env,std::uint64_t id):
    environment(std::move(env)),serial(id),sweeps(contact_spec(environment.spec)) {}

std::unique_ptr<Battle> Battle::attach(Host& host,const Environment& env,const Catalog& catalog,
                                       const Json& bindings,const Json& args,std::uint64_t serial,
                                       const std::map<string,Ship>& drones) {
    check(host.contacts_enabled(),"需要 Jolt，关闭仅轨道模式后重试");
    auto game=std::make_unique<Battle>(env,serial);
    auto& b=*game;
    b.previous=host.state();
    b.start=b.previous.time_s;
    check(b.environment.horizon(b.start)>=tick,"剩余模拟时长不足");
    b.all=boolean(args.at("all"));
    b.enemy_active=boolean(args.at("enemy_active"));
    b.assist=has(args,"assist") && boolean(args.at("assist"));
    b.auto_pause=boolean(args.at("auto_pause"));
    auto blue=catalog.customize(args.at("blue"));
    auto red=catalog.customize(args.at("red"));
    check(!blue.missile && !red.missile && !blue.drone && !red.drone,"请选择主舰配置");
    const auto& assignments=args.at("teams");
    check(assignments.kind=='o' && assignments.object.size()<=4096);
    const auto& friendly=args.at("lead").string();
    const auto& enemy=args.at("target").string();
    check(friendly!=enemy && has(bindings,friendly) && has(bindings,enemy),"请选择两艘不同的飞船");
    check(!drones.count(friendly) && !drones.count(enemy),"开始演习时请以主舰为双方领舰");
    const auto& roster=has(args,"roster")?args.at("roster"):assignments;
    if (has(args,"roster")) check(roster.kind=='o' && roster.object.size()<=64);
    for (const auto& [id,_]:assignments.object) check(has(bindings,id),"名册已经变化");
    std::map<string,int> balance;
    const auto specs=host.specification();
    check(specs.size()==b.previous.ids.size());
    for (std::size_t i=0;i<specs.size();++i) {
        const auto& body=specs[i];
        const auto& id=body.id;
        if (!has(bindings,id)) continue;
        const auto& physics=bindings.at(id);
        Ship ship;
        // Unassigned vessels are passive receivers. They do not acquire a
        // target, enter the fire-control schedule or count towards victory.
        ship.neutral=!b.all && id!=friendly && id!=enemy && !has(assignments,id);
        ship.id=id;
        ship.slot=i;
        ship.generation=host.handle(id).generation;
        check(b.previous.ids[i]==id && ship.generation==physics.at("generation").numeric() &&
              !host.fixed_mass(id),"飞船代际发生变化，请重新载入");
        ship.name=physics.at("name").string();
        ship.primary=physics.at("primary").string();
        env.primary(ship.primary);
        if (drones.count(id)) {
            const auto& old=drones.at(id);
            check(old.generation==ship.generation && (!has(args,"roster") || !has(roster,id)),"已出舱的无人机保留独立配装");
            ship.equip(old.fit);
            ship.blue=has(assignments,id)?boolean(assignments.at(id)):old.blue;
            ship.carrier=old.carrier;
            ship.mission="manual";
            ship.burn_end=old.burn_end;
            for (std::size_t k=0;k<ship.guns.size();++k) ship.guns[k].rounds=old.guns[k].rounds;
            if (!ship.neutral) b.schedule.push_back(id);
            b.ships.emplace(id,std::move(ship));
            continue;
        }
        int& tally=balance[ship.primary];
        ship.blue=!ship.neutral && (has(assignments,id)?boolean(assignments.at(id)):tally<=0);
        if (id==friendly || id==enemy) {
            check(!has(assignments,id) || ship.blue==(id==friendly),"领舰和目标的阵营冲突");
            ship.blue=id==friendly;
        }
        if (!ship.neutral) tally+=ship.blue?1:-1;
        auto fit=ship.neutral?catalog.classes.front():ship.blue?blue:red;
        if (has(args,"roster") && has(roster,id)) fit=catalog.customize(roster.at(id));
        check(!fit.drone && !fit.missile,"参战船需要主舰配置");
        // An overlay cannot change a pre-existing hull, inertial mass or
        // accepted fuel history. This also applies to user-supplied designs.
        fit.radius=body.radius_m;
        fit.dry=physics.at("dry_kg").numeric();
        fit.isp=physics.at("isp_s").numeric();
        fit.fuel=physics.at("fuel_kg").numeric();
        fit.thrust=physics.at("thrust_n").numeric();
        check(fit.dry>0. && fit.isp>0. && b.previous.mass_kg[i]>=fit.dry-1.e-7);
        ship.equip(fit);
        ship.next_action=b.start+3.+(b.ships.size()%48)*.5;
        for (auto& gun:ship.guns) gun.last_training=b.start;
        if (!ship.neutral) b.schedule.push_back(id);
        b.ships.emplace(id,std::move(ship));
    }
    check(b.ships.count(friendly) && b.ships.count(enemy),"参战名单有误");
    if (has(args,"roster")) for (const auto& [id,_]:roster.object)
        check(b.ships.count(id),"单舰配装必须属于当前参战名单");
    for (auto& [id,ship]:b.ships) {
        if (ship.neutral) continue;
        if (b.all) b.designate(ship,b.previous);
        else ship.target=ship.blue?enemy:friendly;
    }
    b.ships.at(friendly).target=enemy;
    b.ships.at(enemy).target=friendly;
    b.record(b.start,"engage",friendly,enemy,b.schedule.size());
    return game;
}
} // namespace combat
