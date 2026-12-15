#include "scenes.hpp"
#include "plans.hpp"
#include <orbit/application.hpp>
#include <orbit/mod.h>
#include "rail_metadata.h"

#include <algorithm>
#include <charconv>
#include <cmath>
#include <stdexcept>

namespace orbit_game {
namespace {
using namespace orbit;
using the_orbit_game_rail::Json;
using the_orbit_game_rail::JsonParser;
using std::string;

void require(bool ok) {
    if (!ok) throw std::invalid_argument("Invalid game request");
}
string q(std::string_view s) {
    string out="\"";
    for (unsigned char c:s) {
        if (c=='"' || c=='\\') out+='\\';
        out+=c<32?' ':static_cast<char>(c);
    }
    return out+'"';
}
string n(double value) {
    char bytes[64];
    const auto r=std::to_chars(bytes,bytes+sizeof(bytes),value,std::chars_format::general);
    require(std::isfinite(value) && r.ec==std::errc{});
    return {bytes,r.ptr};
}
template<class Range,class Encoder>
string list(const Range& data,Encoder encode) {
    string out="[";
    for (const auto& v:data) {
        if (out.size()>1) out+=',';
        out+=encode(v);
    }
    return out+']';
}
string params(const Ship& s) {
    return "\"dry_kg\":"+n(s.dry_kg)+",\"fuel_kg\":"+n(s.fuel_kg)+",\"isp_s\":"+n(s.isp_s)+
        ",\"thrust_n\":"+n(s.thrust_n)+",\"radius_m\":"+n(s.radius_m)+",\"port_id\":"+q(s.port_id)+
        ",\"port_position_m\":"+list(s.port_position_m,n)+",\"port_radius_m\":"+n(s.port_radius_m)+
        ",\"spin_rate_deg_s\":"+n(s.spin_rate_deg_s);
}
string metadata(const SceneInfo& s) {
    return "\"id\":"+q(s.id)+",\"title\":"+q(s.title)+",\"primary\":"+q(s.primary)+
        ",\"epoch\":"+q(s.epoch)+",\"coverage_s\":"+n(s.coverage_s)+",\"count\":"+n(s.count);
}
string catalog(const Scenes& scenes) {
    const auto levels=list(scenes.list(),[](const SceneInfo& s) {
        return "{"+metadata(s)+",\"summary\":"+q(s.summary)+",\"available\":"+(s.available?"true":"false")+
            ",\"reason\":"+q(s.reason)+"}";
    });
    const auto ships=list(scenes.ships(),[](const Ship& s) {
        return "{\"id\":"+q(s.id)+",\"name\":"+q(s.name)+","+params(s)+"}";
    });
    return "{\"levels\":"+levels+",\"ships\":"+ships+"}";
}

// A custom design has a single spherical hull and a fixed initial tensor.
// Never graft a new mass law onto an unrelated multi-tank tensor profile.
void customize(Deployment& d,const Json& design) {
    auto read=[&](const char* key,double lo,double hi) {
        const auto value=design.at(key).numeric();
        require(value>=lo && value<=hi);
        return value;
    };
    auto& s=d.ships.at(d.pilot);
    s.dry_kg=read("dry_kg",1.,1.e9);
    s.fuel_kg=read("fuel_kg",0.,1.e9);
    s.isp_s=read("isp_s",1.,1.e6);
    s.thrust_n=read("thrust_n",1.,1.e10);
    s.radius_m=read("radius_m",.01,1.e4);
    s.port_id.clear();
    s.port_position_m={};
    s.port_radius_m=0.;
    auto pilot=std::find_if(d.bodies.begin(),d.bodies.end(),[&](const auto& b){return b.id==d.pilot;});
    require(pilot!=d.bodies.end());
    for (const auto& other:d.bodies) {
        if (other.id==d.pilot) continue;
        const auto& a=pilot->position_m;
        const auto& b=other.position_m;
        require(std::hypot(a[0]-b[0],a[1]-b[1],a[2]-b[2])>other.radius_m+s.radius_m);
    }
    pilot->mass_stages.clear();
    pilot->shape_center_m={};
    pilot->radius_m=s.radius_m;
    pilot->inertial_mass_kg=s.dry_kg+s.fuel_kg;
    const auto inertia=.4*pilot->inertial_mass_kg*s.radius_m*s.radius_m;
    pilot->inertia_kg_m2=Tensor{inertia,inertia,inertia,0.,0.,0.};
}

std::vector<Node> parse_nodes(const Json& nodes,double boundary) {
    require(nodes.kind=='a' && !nodes.array.empty() && nodes.array.size()<=128);
    std::vector<Node> result;
    for (const auto& item:nodes.array) {
        Node node;
        node.id=item.at("id").string();
        const auto& kind=item.at("kind").string();
        const auto offset=item.at("at_s").numeric();
        require(offset>=0.);
        node.at_s=boundary+offset;
        if (item.object.count("duration_s")) node.duration_s=item.at("duration_s").numeric();
        require((kind=="impulse" && node.duration_s==0.) || (kind=="burn" && node.duration_s>0.));
        const auto& vec=item.at("vector");
        require(vec.kind=='a' && vec.array.size()==3);
        for (int j=0;j<3;++j) node.vector[j]=vec.array[j].numeric();
        const string frame=item.object.count("frame")?item.at("frame").string():"inertial";
        if (frame=="RTN") node.frame=Frame::RTN;
        else if (frame=="VNB") node.frame=Frame::VNB;
        else require(frame=="inertial");
        result.push_back(node);
    }
    return result;
}
string nodes_json(const std::vector<Node>& nodes,double origin) {
    return list(nodes,[&](const Node& node){
        return "{\"id\":"+q(node.id)+",\"kind\":"+q(node.duration_s?"burn":"impulse")+
            ",\"at_s\":"+n(node.at_s-origin)+",\"duration_s\":"+n(node.duration_s)+
            ",\"frame\":"+q(node.frame==Frame::RTN?"RTN":node.frame==Frame::VNB?"VNB":"inertial")+
            ",\"vector\":"+list(node.vector,n)+"}";
    });
}

string tracks(const Craft& c,const std::vector<Sample>& samples,bool draft,bool fitted=false) {
    auto path=[&](const char* kind,Row Sample::*row,Row Sample::*primary){
        const auto points=list(samples,[&](const Sample& s){
            Vec3 xyz;
            for (int j=0;j<3;++j) xyz[j]=(s.*row)[j]-(s.*primary)[j];
            return list(xyz,n);
        });
        return "{\"id\":"+q(c.body.id)+",\"origin\":"+q(c.primary)+",\"kind\":"+q(kind)+
            ",\"points_m\":"+points+"}";
    };
    string result="[";
    if (draft) result+=path("base",&Sample::baseline,&Sample::baseline_primary)+",";
    if (fitted) result+=path("ideal",&Sample::ideal,&Sample::ideal_primary)+",";
    return result+path(draft?"draft":"base",&Sample::state,&Sample::primary)+"]";
}
string preview_json(const Craft& c,const Proposal& p) {
    return "{\"token\":"+q(p.token)+",\"plan_id\":"+q(p.plan_id)+",\"revision\":"+n(p.revision)+
        ",\"effective_s\":"+n(p.boundary_s)+",\"end_s\":"+n(p.end_s)+",\"fuel_kg\":"+n(p.fuel_kg)+
        ",\"total_fuel_kg\":"+n(p.total_fuel_kg)+",\"mass_after_kg\":"+n(p.remaining_kg+c.dry_mass_kg)+
        ",\"remaining_kg\":"+n(p.remaining_kg)+
        ",\"delta_v_m_s\":"+n(p.delta_v_m_s)+",\"miss_m\":"+n(p.miss_m)+
        ",\"relative_speed_m_s\":"+n(p.relative_speed_m_s)+",\"altitude_m\":"+n(p.altitude_m)+
        ",\"nodes\":"+nodes_json(p.nodes,p.boundary_s)+",\"tracks\":"+tracks(c,p.samples,true,p.kind=="fit")+"}";
}

class Game final:public Application {
    AppContext context;
    Scenes scenes;
    Deployment current;
    std::unique_ptr<Planner> planner;
    Craft pending;
    double effective{};
    bool fleet_pending=false, fleet_active=false;

    AppResult replace(Host& host,Deployment next) {
        next.spec.contacts=context.defaults.contacts;
        next.spec.jolt_executable=context.defaults.jolt_executable;
        Host staged(next.spec,std::move(next.bodies));
        staged.load(context.controllers);
        const auto& scene=next.scene;
        string result="{"+metadata(scene)+",\"level\":"+q(scene.id)+",\"pilot\":"+q(next.pilot)+
            ",\"target\":"+q(next.target)+",\"focus\":"+q(next.focus)+"}";
        auto fresh=std::make_unique<Planner>();
        host=std::move(staged);
        current=std::move(next);
        planner=std::move(fresh);
        fleet_pending=fleet_active=false;
        pending={};
        return {std::move(result),{},true};
    }

    Proposal preview(Host& host,const Craft& craft,const Json& args) {
        const auto& mode=args.at("mode").string();
        const auto start=args.at("effective_s").numeric();
        if (mode=="fleet") {
            const auto& f=current.fleet;
            require(current.scene.id=="stress-burn" && start==f.delay);
            std::vector<Craft> ships;
            for (const auto& [id,s]:current.ships)
                ships.push_back({host.handle(id),current.primaries.at(id),s.dry_kg,s.isp_s,s.thrust_n});
            return planner->fleet(host,craft,ships,f.delay,f.duration,f.thrust,f.stop);
        }
        if (mode=="abort") return planner->abort(host,craft,start);
        if (mode=="circularize") return planner->transfer(host,craft,args.at("altitude_m").numeric(),start);
        if (mode=="rendezvous") {
            const auto& id=args.at("target_id").string();
            require(current.primaries.at(id)==craft.primary);
            return planner->rendezvous(host,craft,host.handle(id),args.at("clearance_m").numeric(),
                                       args.at("flight_s").numeric());
        }
        const auto horizon=args.at("horizon_s").numeric();
        auto nodes=parse_nodes(args.at("nodes"),start);
        if (mode=="fit") return planner->fit(host,craft,std::move(nodes),start,horizon);
        require(mode=="manual");
        return planner->manual(host,craft,std::move(nodes),start,horizon);
    }

    AppResult process(Host& host,const string& verb,const Json& args,bool paused) {
        require(args.kind=='o');
        if (verb=="catalog") return {catalog(scenes),{}};
        require(paused);
        if (verb=="menu") return replace(host,{});
        if (verb=="load") {
            auto next=scenes.deploy(args.at("level").string(),
                args.object.count("pilot_ship")?args.at("pilot_ship").string():"");
            if (args.object.count("custom_ship")) customize(next,args.at("custom_ship"));
            return replace(host,std::move(next));
        }
        require(!current.scene.id.empty());
        if (verb=="step") {
            const double duration=args.at("duration_s").numeric();
            const auto large=fleet_active?std::max(120.,current.fleet.stop-host.time_s()):120.;
            const auto bound=host.passive()?(current.ships.size()>512?large:86400.):60.;
            const double end=host.time_s()+duration;
            require(duration>0. && duration<=bound && end>host.time_s());
            require(!current.scene.coverage_s || end<=current.scene.coverage_s);
            planner->invalidate();
            host.coast_to(end);
            return {"{\"time_s\":"+n(host.time_s())+"}",{}};
        }
        if (verb=="commit") {
            const auto s=planner->confirm(host,pending,args.at("token").string(),args.at("confirmed").kind=='t');
            fleet_active=fleet_pending;
            return {"{\"body_id\":"+q(pending.body.id)+",\"revision\":"+n(s.revision)+
                ",\"plan_id\":"+q(s.plan_id)+",\"effective_s\":"+n(effective)+"}",{}};
        }
        const auto& id=args.at("body_id").string();
        const auto& ship=current.ships.at(id);
        Craft c{host.handle(id),current.primaries.at(id),ship.dry_kg,ship.isp_s,ship.thrust_n};
        require(c.body.generation==args.at("generation").numeric());
        if (verb=="status") {
            const auto s=planner->status(host,c);
            return {"{\"plan_id\":"+q(s.plan_id)+",\"revision\":"+n(s.revision)+",\"active\":"+
                (s.active?"true":"false")+",\"remaining_kg\":"+n(s.remaining_kg)+
                ",\"consumed_kg\":"+n(s.consumed_kg)+",\"nodes\":"+nodes_json(s.nodes,0.)+"}",{}};
        }
        if (verb=="forecast") {
            return {"{\"tracks\":"+tracks(c,forecast(host,c,args.at("horizon_s").numeric()),false)+"}",{}};
        }
        require(verb=="preview");
        planner->invalidate();
        const auto plan=preview(host,c,args);
        fleet_pending=args.at("mode").string()=="fleet";
        pending=c;
        effective=plan.boundary_s;
        return {preview_json(c,plan),{}};
    }

public:
    explicit Game(const AppContext& ctx):context(ctx),scenes(ctx.assets) {}
    void destroy() noexcept override {delete this;}
    AppResult request(Host& host,const string& verb,const string& json,bool paused) noexcept override {
        try {
            return process(host,verb,JsonParser(json).parse().at("args"),paused);
        } catch (...) {
            if (verb=="load") return {{},"关卡或船型无效，请检查星历完整性和初始间距。"};
            if (verb=="preview") return {{},host.contacts_enabled()?
                "预览未通过，请检查轨迹接触、推力、燃料、可达性和时间范围。":"机动预览需要 Jolt 接触服务。"};
            if (verb=="commit") return {{},"请重新预览并确认当前计划。"};
            if (verb=="step") return {{},"请检查星历范围。控制器工作时最多步进 60 秒，大型船队最多 120 秒。"};
            return {{},"无法执行操作，请核对当前场景和指令。"};
        }
    }
    Presentation describe(const string& id) const override {
        const auto name=current.names.count(id)?current.names.at(id):id;
        const auto it=current.ships.find(id);
        if (it==current.ships.end()) return {name,"{\"dynamic\":false}"};
        return {name,"{\"dynamic\":true,\"primary\":"+q(current.primaries.at(id))+
            ",\"ship_type\":"+q(it->second.id)+",\"model\":"+q(it->second.id)+","+params(it->second)+"}"};
    }
    bool permits(const string& command,const string& mod,const string& verb,const string& id) const override {
        if (current.scene.id.empty()) return false;
        if (command=="runtime_timing" || command=="clock.step") return true;
        return command=="mod.command" && (verb=="status" ||
            ((mod=="attitude" || mod=="sunlight") && current.ships.count(id)));
    }
};
} // namespace
} // namespace orbit_game

extern "C" ORBIT_MOD_EXPORT orbit::Application* orbit_create_application(
        unsigned version,const orbit::AppContext& context) noexcept {
    if (version!=orbit::application_api) return nullptr;
    try {return new orbit_game::Game(context);} catch (...) {return nullptr;}
}
