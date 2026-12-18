#include "battle.hpp"
#include <orbit/mod.h>

namespace combat {
static_assert(COMBAT_APP_API==orbit::application_api,"Combat extension requires the matching application SDK");
namespace {
// OrbitGame opens this trusted extension with the public SDK loader. Only
// OrbitGame owns the session and advances the live clock.
class FlightCombat final:public orbit::Application {
    Catalog catalog;
    Environment env;
    Json roster;
    std::map<string,Ship> auxiliary;
    std::unique_ptr<Battle> battle,staged;
    std::uint64_t sequence=0;
    using Reply=orbit::AppResult;

    string nearest(const State& s) const {
        std::vector<std::size_t> candidates;
        for (std::size_t i=0;i<s.ids.size();++i)
            if (has(roster,s.ids[i]) && !auxiliary.count(s.ids[i])) candidates.push_back(i);
        check(candidates.size()>1,"没有可用的双船组合");
        std::size_t left=0,right=0;
        double best=1.e100;
        for (std::size_t i=0;i+1<candidates.size();++i) {
            const auto a=candidates[i];
            for (std::size_t j=i+1;j<candidates.size();++j) {
                const auto b=candidates[j];
                const auto r=pos(s.rows[a])-pos(s.rows[b]);
                const auto d=dot(r,r);
                if (d<best) {left=a;right=b;best=d;}
            }
        }
        return "{\"lead\":"+quote(s.ids[left])+",\"target\":"+quote(s.ids[right])+
            ",\"distance_m\":"+num(std::sqrt(best))+"}";
    }

    Reply dispatch(Host& host,const string& verb,const Json& args,bool paused) {
        check(args.kind=='o');
        if (verb=="flight.bind") {
            check(roster.kind!='o' && args.at("protocol").numeric()==2 && args.at("missile_api").numeric()==1);
            roster=args.at("ships");
            check(roster.kind=='o');
            env.end=args.at("end_s").numeric();
            for (const auto& spec:host.specification()) if (!has(roster,spec.id) && host.fixed_mass(spec.id))
                env.sources.push_back(spec);
            check(!env.sources.empty());
            return {"{\"flight_addon\":1,\"protocol\":2,\"missile_api\":1}",{}};
        }
        check(roster.kind=='o',"此扩展需由轨道飞行应用加载");
        if (verb=="flight.roster") {
            check(paused && !battle && args.at("ships").kind=='o',"请在暂停的飞行中开始演习");
            roster=args.at("ships");
            return {"{}",{}};
        }
        if (verb=="catalog") return {catalog.describe(),{}};
        if (verb=="nearby") {
            check(paused && !battle,"请在开始演习前暂停");
            return {nearest(host.state()),{}};
        }
        if (verb=="configure") return {inspect_design(catalog.customize(args)),{}};
        if (verb=="status") {
            return {battle?battle->status(host.state(),args):"{\"protocol\":2,\"active\":false}",{}};
        }
        if (verb=="start") {
            check(paused && !battle,"请在暂停的飞行中开始演习");
            check(args.at("protocol").numeric()==2,"战斗扩展版本不匹配");
            auto next=Battle::attach(host,env,catalog,roster,args,sequence+1,auxiliary);
            auto reply="{\"sortie\":"+num(sequence+1)+",\"participants\":"+num(next->schedule.size())+"}";
            battle=std::move(next);
            ++sequence;
            return {std::move(reply),{}};
        }
        check(bool(battle),"尚未开始演习");
        if (verb=="flight.accept" || verb=="flight.reject") {
            if (verb=="flight.accept") {
                check(bool(staged));
                battle.swap(staged);
            }
            staged.reset();
            return {"{}",{}};
        }
        if (verb=="flight.tick") {
            const bool pause=battle->observe(host,static_cast<std::uint64_t>(args.at("after").numeric()),
                                              boolean(args.at("boundary")));
            return {string("{\"pause\":")+flag(pause)+",\"complete\":"+flag(!battle->result.empty())+"}",{}};
        }
        check(args.at("sortie").numeric()==double(sequence),"本次演习已变化");
        if (verb=="end") {
            check(paused,"请先暂停再结束演习");
            // Released drones remain ordinary bodies. Preserve their role and
            // current magazine if another exercise starts in this level.
            auto held=auxiliary;
            for (const auto& [id,ship]:battle->ships)
                if (ship.fit.drone) held.insert_or_assign(id,ship);
            auxiliary.swap(held);
            battle.reset();
            return {"{}",{}};
        }
        check(battle->result.empty(),"演习已结束，仍可继续飞行");
        if (verb=="solve") return {battle->solution(host.state(),args),{}};
        if (verb=="predict_missile") {
            check(paused,"请先暂停再预测导弹轨迹");
            return {battle->predict_missile(host.state(),args),{}};
        }
        if (verb=="order") return {battle->order(host,args),{}};
        check(verb=="deploy" && paused,"无人机出舱前请暂停");
        auto pending=battle->branch();
        auto result=pending->deploy_drones(host,args);
        staged=std::move(pending);
        return {std::move(result),{},true};
    }
public:
    explicit FlightCombat(const orbit::AppContext& context):catalog(context.assets) {
        env.spec=context.defaults;
    }
    void destroy() noexcept override {delete this;}
    Reply request(Host& host,const string& verb,const string& json,bool paused) noexcept override {
        try {
            return dispatch(host,verb,JsonParser(json).parse().at("args"),paused);
        } catch (const Refusal& error) {
            string reason=error.what();
            std::replace_if(reason.begin(),reason.end(),[](unsigned char c){return c<32;},' ');
            return {{},reason};
        } catch (const std::invalid_argument&) {
            return {{},"请检查战斗配置、轨道参数和时间范围"};
        } catch (...) {
            return {{},"战斗操作失败，请检查舰船、轨道与接触服务"};
        }
    }
    bool permits(const string& name,const string&,const string& verb,const string& id) const override {
        if (name=="flight.manual") {
            if (!battle || !battle->ships.count(id) || !battle->result.empty()) return true;
            const auto& ship=battle->ships.at(id);
            return ship.neutral || (ship.alive() && (!ship.fit.drone || ship.mission=="manual"));
        }
        return name=="app.query" && (verb=="catalog" || verb=="status" || verb=="configure" || verb=="solve" ||
            verb=="predict_missile" || verb=="nearby");
    }
    orbit::Presentation describe(const string& id) const override {
        if (!staged || !staged->ships.count(id)) return {id,"{}"};
        const auto& s=staged->ships.at(id);
        check(s.fit.drone);
        return {s.name,"{\"primary\":"+quote(s.primary)+",\"type\":"+quote(s.fit.id)+
            ",\"radius_m\":"+num(s.fit.radius)+",\"dry_kg\":"+num(s.fit.dry)+
            ",\"fuel_kg\":"+num(s.fit.fuel)+",\"isp_s\":"+num(s.fit.isp)+",\"thrust_n\":"+num(s.fit.thrust)+
            ",\"turn_deg_s\":"+num(s.fit.turn/rad)+"}"};
    }
};
} // namespace
} // namespace combat

extern "C" ORBIT_MOD_EXPORT orbit::Application* orbit_create_application(
    unsigned version,const orbit::AppContext& ctx) noexcept {
    if (version!=orbit::application_api) return nullptr;
    try {return new combat::FlightCombat(ctx);} catch (...) {return nullptr;}
}
