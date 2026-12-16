#include "scenes.hpp"
#include "plans.hpp"
#include <orbit_constraints.hpp>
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
using constraints::Rig;
static_assert(ORBIT_REQUIRED_APP_API==application_api,"Application and installed engine disagree");
static_assert(ORBIT_REQUIRED_CONTROLLER_ABI==ORBIT_MOD_ABI_VERSION,"Controller ABI mismatch");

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
        ",\"spin_rate_deg_s\":"+n(s.spin_rate_deg_s)+
        ",\"rotational\":"+(s.fixed_pitch_inertia>0. || !s.tanks.empty()?"true":"false")+
        ",\"max_torque_nm\":"+list(s.max_torque_nm,n)+",\"max_rate_deg_s\":"+list(s.max_rate_deg_s,n)+
        ",\"delay_s\":"+n(s.delay_s)+
        ",\"fixed_pitch_inertia_kg_m2\":"+n(s.fixed_pitch_inertia);
}
string metadata(const SceneInfo& s) {
    auto boolean=[](bool value){return value?"true":"false";};
    string result="\"id\":"+q(s.id)+",\"title\":"+q(s.title)+",\"primary\":"+q(s.primary)+
        ",\"rail\":"+q(s.rail)+",\"duration_s\":"+n(s.duration_s)+
        ",\"default_rail\":"+q(s.default_rail)+",\"default_coverage_s\":"+n(s.default_coverage_s)+
        ",\"epoch\":"+q(s.epoch)+",\"coverage_s\":"+n(s.coverage_s)+",\"count\":"+n(s.count)+
        ",\"view\":"+q(s.view)+",\"reference\":"+q(s.reference)+",\"hint\":"+q(s.hint)+",\"pilot_ship\":"+q(s.pilot_ship)+
        ",\"altitude_km\":"+n(s.altitude_km)+",\"fit_hulls\":"+boolean(s.fit_hulls)+
        ",\"allow_ship_selection\":"+boolean(s.allow_ship_selection)+
        ",\"allow_personal_ships\":"+boolean(s.allow_personal_ships);
    const auto& t=s.transfer;
    if (!t.target.empty()) result+=",\"transfer\":{\"target\":"+q(t.target)+",\"days\":"+n(t.days)+
        ",\"altitude_km\":"+n(t.altitude_km)+",\"capture\":"+boolean(t.capture)+",\"optimize\":"+boolean(t.optimize)+"}";
    if (s.rendezvous.max_gap_m>0.) result+=",\"rendezvous\":{\"max_gap_m\":"+n(s.rendezvous.max_gap_m)+
        ",\"max_speed_m_s\":"+n(s.rendezvous.max_speed_m_s)+"}";
    const auto& f=s.fleet;
    if (f.duration>0.) result+=",\"benchmark\":{\"kind\":\"fleet_burn\",\"at_s\":"+n(f.delay)+
        ",\"duration_s\":"+n(f.duration)+",\"thrust_n\":"+n(f.thrust)+",\"stop_s\":"+n(f.stop)+"}";
    const auto& c=s.contact;
    if (s.contact_pair) result+=",\"contact_pair\":{\"advance_s\":"+n(c.advance)+
        ",\"step_limit_s\":"+n(c.step_limit)+",\"restitution\":"+n(c.policy.restitution)+
        ",\"separation_m_s\":"+n(c.separation)+"}";
    return result;
}

FlightSettings flight_settings(const Json& args) {
    FlightSettings settings;
    auto path=[](const Json& value) {
        const auto& s=value.string();
        require(s.find('\0')==string::npos);
        auto p=std::filesystem::u8path(s);
        require(p.empty() || p.is_absolute());
        return p;
    };
    if (args.object.count("rail_dir")) settings.directory=path(args.at("rail_dir"));
    if (args.object.count("levels")) {
        const auto& levels=args.at("levels");
        require(levels.kind=='o');
        for (const auto& [id,row]:levels.object) {
            require(row.kind=='o');
            auto& choice=settings.levels[id];
            if (row.object.count("rail_path")) choice.file=path(row.at("rail_path"));
            if (row.object.count("sha256")) choice.sha256=row.at("sha256").string();
            if (row.object.count("duration_s")) choice.duration_s=row.at("duration_s").numeric();
        }
    }
    return settings;
}

string catalog(const Scenes& scenes,bool contacts,const FlightSettings& settings) {
    auto choices=scenes.list(settings);
    for (auto& scene:choices) if (scene.contact_pair && !contacts) {
        scene.available=false;
        scene.reason="需要 Jolt 接触服务";
    }
    const auto levels=list(choices,[](const SceneInfo& s) {
        return "{"+metadata(s)+",\"summary\":"+q(s.summary)+",\"available\":"+(s.available?"true":"false")+
            ",\"reason\":"+q(s.reason)+",\"goals\":"+list(s.goals,q)+
            ",\"altitudes_km\":"+list(s.altitudes_km,n)+(s.regions.empty()?"":",\"regions\":"+list(s.regions,[](const auto& r){
                return "{\"primary\":"+q(r.primary)+",\"label\":"+q(r.label)+",\"count\":"+n(r.count)+"}";
            }))+"}";
    });
    const auto ships=list(scenes.ships(),[](const Ship& s) {
        const auto tanks=list(s.tanks,[](const Ship::Tank& t){
            return "{\"id\":"+q(t.id)+",\"empty_kg\":"+n(t.empty_kg)+",\"full_kg\":"+n(t.full_kg)+
                ",\"pitch_inertia\":"+n(t.pitch_inertia)+",\"specific_pitch\":"+n(t.specific_pitch)+
                ",\"lever_squared\":"+n(t.lever_squared)+"}";
        });
        return "{\"id\":"+q(s.id)+",\"name\":"+q(s.name)+",\"tanks\":"+tanks+","+params(s)+"}";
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
    s.tanks.clear();
    pilot->shape_center_m={};
    pilot->radius_m=s.radius_m;
    pilot->inertial_mass_kg=s.dry_kg+s.fuel_kg;
    const auto inertia=.4*pilot->inertial_mass_kg*s.radius_m*s.radius_m;
    s.fixed_pitch_inertia=inertia;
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
        else if (frame=="body" && node.duration_s>0.) node.frame=Frame::Body;
        else require(frame=="inertial");
        result.push_back(node);
    }
    return result;
}
string nodes_json(const std::vector<Node>& nodes,double origin) {
    return list(nodes,[&](const Node& node){
        return "{\"id\":"+q(node.id)+",\"kind\":"+q(node.duration_s?"burn":"impulse")+
            ",\"at_s\":"+n(node.at_s-origin)+",\"duration_s\":"+n(node.duration_s)+
            ",\"frame\":"+q(node.frame==Frame::RTN?"RTN":node.frame==Frame::VNB?"VNB":
                            node.frame==Frame::Body?"body":"inertial")+
            ",\"vector\":"+list(node.vector,n)+"}";
    });
}

// JSON fields shared by the forecast and proposal replies. The legacy
// primary-relative points remain available alongside the absolute SI states.
string trajectory_fields(const Craft& c,const std::vector<Sample>& samples,bool draft,bool fitted=false) {
    auto path=[&](const char* kind,Row Sample::*row,Row Sample::*primary){
        const auto points=list(samples,[&](const Sample& s){
            Vec3 xyz;
            for (int j=0;j<3;++j) xyz[j]=(s.*row)[j]-(s.*primary)[j];
            return list(xyz,n);
        });
        return "{\"id\":"+q(c.body.id)+",\"origin\":"+q(c.primary)+",\"kind\":"+q(kind)+
            ",\"points_m\":"+points+",\"states\":"+list(samples,[&](const Sample& s){return list(s.*row,n);})+"}";
    };
    string result="\"tracks\":[";
    if (draft) result+=path("base",&Sample::baseline,&Sample::baseline_primary)+",";
    if (fitted) result+=path("ideal",&Sample::ideal,&Sample::ideal_primary)+",";
    result+=path(draft?"draft":"base",&Sample::state,&Sample::primary);
    result+="],\"times_s\":"+list(samples,[](const Sample& s){return n(s.time_s);})+
            ",\"fuel_samples_kg\":"+list(samples,[](const Sample& s){return n(s.fuel_kg);});
    auto references=[&](auto member){
        string data="{";
        if (!samples.empty()) {
            const auto& first=samples.front().*member;
            for (size_t i=0;i<first.size();++i) {
                if (i) data+=',';
                data+=q(first[i].first)+":"+list(samples,[&](const Sample& s){
                    return list((s.*member).at(i).second,n);
                });
            }
        }
        return data+"}";
    };
    result+=",\"reference_states\":"+references(&Sample::context);
    if (!samples.empty() && !samples.front().fleet_context.empty())
        result+=",\"draft_states\":"+references(&Sample::fleet_context);
    return result;
}
string preview_json(const Craft& c,const Proposal& p) {
    const auto encounters=list(p.encounters,[](const Encounter& e){
        return "{\"id\":"+q(e.id)+",\"time_s\":"+n(e.time_s)+",\"altitude_m\":"+n(e.altitude_m)+
            ",\"speed_m_s\":"+n(e.speed_m_s)+",\"turn_rad\":"+n(e.turn_rad)+"}";
    });
    return "{\"token\":"+q(p.token)+",\"plan_id\":"+q(p.plan_id)+",\"revision\":"+n(p.revision)+
        ",\"effective_s\":"+n(p.boundary_s)+",\"end_s\":"+n(p.end_s)+",\"fuel_kg\":"+n(p.fuel_kg)+
        ",\"total_fuel_kg\":"+n(p.total_fuel_kg)+",\"mass_after_kg\":"+n(p.remaining_kg+c.dry_mass_kg)+
        ",\"remaining_kg\":"+n(p.remaining_kg)+
        ",\"delta_v_m_s\":"+n(p.delta_v_m_s)+",\"miss_m\":"+n(p.miss_m)+
        ",\"relative_speed_m_s\":"+n(p.relative_speed_m_s)+",\"altitude_m\":"+n(p.altitude_m)+
        ",\"encounters\":"+encounters+",\"candidates\":"+n(p.candidates)+
        ",\"nodes\":"+nodes_json(p.nodes,p.boundary_s)+","+trajectory_fields(c,p.samples,true,p.kind=="fit")+"}";
}

string rig_json(const Rig& rig,const std::vector<constraints::Hit>& hits={}) {
    const auto a=rig.center_m(0,"port"), b=rig.center_m(1,"port");
    auto port_radius=[&](size_t i){
        const auto& shapes=rig.shapes(i);
        return std::find_if(shapes.begin(),shapes.end(),[](const auto& shape){return shape.port;})->radius_m;
    };
    const double gap=std::hypot(a[0]-b[0],a[1]-b[1],a[2]-b[2])-port_radius(0)-port_radius(1);
    const auto events=list(hits,[](const auto& h){
        return "{\"time_s\":"+n(h.time_s)+",\"first\":"+q(h.first_shape)+",\"second\":"+q(h.second_shape)+
            ",\"closing_m_s\":"+n(h.closing_m_s)+",\"impulse_ns\":"+n(h.impulse_ns)+
            ",\"locked\":"+(h.locked?"true":"false")+"}";
    });
    return string("{\"armed\":")+(rig.armed()?"true":"false")+",\"locked\":"+(rig.locked()?"true":"false")+
        ",\"gap_m\":"+n(gap)+",\"mass_kg\":"+n(rig.totals().mass_kg)+
        ",\"ports_m\":["+list(a,n)+","+list(b,n)+"],\"hits\":"+events+"}";
}

class Game final:public Application {
    AppContext context;
    Scenes scenes;
    Deployment current;
    std::unique_ptr<Planner> planner;
    Craft pending;
    double effective{};
    bool fleet_pending=false, fleet_active=false;
    std::optional<Rig> rig;

    AppResult replace(Host& host,Deployment next) {
        auto local=std::move(next.rig);
        next.spec.contacts=context.defaults.contacts;
        next.spec.jolt_executable=context.defaults.jolt_executable;
        Host staged(next.spec,std::move(next.bodies));
        staged.load(context.controllers);
        if (!local) {
            for (const auto& [id,ship]:next.ships) {
                auto rates=ship.max_rate_deg_s;
                for (double& rate:rates) rate*=0.017453292519943295;
                staged.set_rotation_limits(staged.handle(id),{ship.max_torque_nm,rates,ship.delay_s});
            }
        }
        const auto& scene=next.scene;
        string result="{"+metadata(scene)+",\"level\":"+q(scene.id)+",\"pilot\":"+q(next.pilot)+
            ",\"target\":"+q(next.target)+",\"focus\":"+q(next.focus)+
            (local?",\"dock\":"+rig_json(*local):"")+"}";
        auto fresh=std::make_unique<Planner>();
        host=std::move(staged);
        current=std::move(next);
        rig=std::move(local);
        planner=std::move(fresh);
        fleet_pending=fleet_active=false;
        pending={};
        return {std::move(result),{},true};
    }

    AppResult dock(Host& host,const string& verb,const Json& args) {
        // Stage both the physical pair and its presentation world. The latter
        // never integrates independently or emits an authoritative contact.
        Rig next=*rig;
        std::vector<constraints::Hit> hits;
        if (verb=="step") {
            const double dt=args.at("duration_s").numeric();
            require(dt>0. && dt<=current.scene.contact.step_limit);
            require(!current.scene.end_s() || next.time_s()+dt<=current.scene.end_s());
            // Rail bodies provide a sky for this local exercise only. The
            // constrained pair must still evolve in its free-space Jolt rig.
            WorldSpec local;
            local.contacts=current.spec.contacts;
            local.jolt_executable=current.spec.jolt_executable;
            hits=next.advance_to(next.time_s()+dt,local);
        } else if (verb=="dock.arm") {
            const char flag=args.at("enabled").kind;
            require(flag=='t'||flag=='f');
            next.set_armed(flag=='t');
        } else {
            require(verb=="dock.release" && args.at("confirmed").kind=='t' && next.locked());
            next.separate(current.scene.contact.separation);
        }
        auto spec=current.spec;
        spec.initial_time_s=next.time_s();
        Host staged(spec,next.bodies());
        staged.load(context.controllers);
        const string result="{\"dock\":"+rig_json(next,hits)+"}";
        host=std::move(staged);
        rig=std::move(next);
        return {result,{}};
    }

    Proposal preview(Host& host,const Craft& craft,const Json& args) {
        const auto& mode=args.at("mode").string();
        const auto start=args.at("effective_s").numeric();
        if (mode=="journey") {
            require(!current.scene.transfer.target.empty() && current.ships.size()==1 && host.passive());
            Journey j;
            j.background=current.spec;
            j.coverage_s=current.scene.end_s();
            j.target=args.at("target_id").string();
            j.departure_s=start;
            j.flight_s=args.at("flight_s").numeric();
            j.altitude_m=args.at("altitude_m").numeric();
            const auto flag=[&](const char* k) {
                const char v=args.at(k).kind;
                require(v=='t' || v=='f');
                return v=='t';
            };
            j.capture=flag("capture");
            j.finite=flag("finite");
            j.optimize=flag("optimize");
            j.auto_via=flag("auto_via");
            const auto& via=args.at("via");
            require(via.kind=='a' && via.array.size()<=6 && (!j.auto_via || via.array.empty()));
            for (const auto& body:via.array) j.via.push_back(body.string());
            return planner->journey(host,craft,j);
        }
        if (mode=="fleet") {
            const auto& f=current.scene.fleet;
            require(f.duration>0. && start==f.delay);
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
        if (verb=="catalog") return {catalog(scenes,context.defaults.contacts,flight_settings(args)),{}};
        require(paused);
        if (verb=="menu") return replace(host,{});
        if (verb=="load") {
            const auto settings=flight_settings(args);
            auto next=scenes.deploy(args.at("level").string(),
                args.object.count("pilot_ship")?args.at("pilot_ship").string():"",settings);
            require(!next.rig || context.defaults.contacts);
            if (args.object.count("custom_ship")) {
                require(next.scene.allow_ship_selection);
                customize(next,args.at("custom_ship"));
            }
            return replace(host,std::move(next));
        }
        require(!current.scene.id.empty());
        if (rig) return dock(host,verb,args);
        if (verb=="step") {
            const double duration=args.at("duration_s").numeric();
            const auto large=fleet_active?std::max(120.,current.scene.fleet.stop-host.time_s()):120.;
            const auto bound=host.passive()?(current.ships.size()>512?large:86400.):60.;
            const double end=host.time_s()+duration;
            require(duration>0. && duration<=bound && end>host.time_s());
            require(!current.scene.end_s() || end<=current.scene.end_s());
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
        if (args.object.count("watch")) {
            const auto& watched=args.at("watch");
            require(watched.kind=='a' && watched.array.size()<=16);
            for (const auto& item:watched.array) {
                const auto& other=item.string();
                if (current.ships.count(other)) c.watched.push_back(other);
            }
        }
        if (verb=="status") {
            const auto s=planner->status(host,c);
            return {"{\"plan_id\":"+q(s.plan_id)+",\"revision\":"+n(s.revision)+",\"active\":"+
                (s.active?"true":"false")+",\"remaining_kg\":"+n(s.remaining_kg)+
                ",\"consumed_kg\":"+n(s.consumed_kg)+",\"nodes\":"+nodes_json(s.nodes,0.)+"}",{}};
        }
        if (verb=="forecast") {
            require(!current.scene.end_s() || host.time_s()+args.at("horizon_s").numeric()<=current.scene.end_s());
            return {"{"+trajectory_fields(c,forecast(host,c,args.at("horizon_s").numeric()),false)+"}",{}};
        }
        require(verb=="preview");
        planner->invalidate();
        Proposal plan;
        try {plan=preview(host,c,args);}
        catch (const std::exception& e) {
            if (args.at("mode").string()!="journey") throw;
            if (string(e.what())=="Preview time budget exceeded")
                return {{},"远航复核超出时间预算。可缩短飞行时间或减少途经站。"};
            return {{},"未找到通过复核的航线。请检查目标、途经顺序、星历时长、推进剂和控制器。"};
        }
        if (current.scene.end_s() && plan.end_s>current.scene.end_s()) {
            planner->invalidate();
            return {{},"计划超出本关模拟时长，请缩短计划或在主菜单调整时长。"};
        }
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
        if (it==current.ships.end()) {
            const auto p=current.primaries.find(id);
            return {name,"{\"dynamic\":false,\"primary\":"+q(p==current.primaries.end()?current.central_body:p->second)+"}"};
        }
        return {name,"{\"dynamic\":true,\"primary\":"+q(current.primaries.at(id))+
            ",\"ship_type\":"+q(it->second.id)+",\"model\":"+q(it->second.model)+","+params(it->second)+"}"};
    }
    bool permits(const string& command,const string& mod,const string& verb,const string& id) const override {
        if (current.scene.id.empty() || rig) return false;
        if (command=="runtime_timing") return true;
        if (command=="clock.step") return !current.scene.duration_s;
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
