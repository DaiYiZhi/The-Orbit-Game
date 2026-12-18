#include "scenes.hpp"
#include "plans.hpp"
#include "sketch.hpp"
#include "flight_clock.hpp"
#include <orbit_constraints.hpp>
#include <orbit/application.hpp>
#include <orbit/mod.h>
#include "rail_metadata.h"

#include <algorithm>
#include <charconv>
#include <cmath>
#include <fstream>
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
constexpr std::array<Avoidance,3> avoidance_modes{Avoidance::Surfaces,Avoidance::All,Avoidance::Off};
string avoidance_name(Avoidance mode) {
    switch (mode) {
        case Avoidance::Surfaces: return "surfaces";
        case Avoidance::All: return "all";
        case Avoidance::Off: return "off";
    }
    throw std::invalid_argument("Invalid search settings");
}
string planning_settings() {
    return "{\"contact_modes\":"+list(avoidance_modes,[](auto mode){return q(avoidance_name(mode));})+
        ",\"contact_mode\":"+q(avoidance_name(default_avoidance))+
        ",\"objectives\":[\"min_dv\",\"earliest\",\"shortest\",\"balanced\"]"+
        ",\"select_primary\":true,\"max_assists\":6,\"beam_limit\":64,\"assists\":{\"min\":1,\"max\":2,\"beam_width\":4,\"flyby_floor_m\":100000}"+
        ",\"max_workers\":"+std::to_string(orbit_planner::max_workers)+
        ",\"auto_workers\":"+std::to_string(orbit_planner::search_workers(0))+"}";
}
string metadata(const SceneInfo& s) {
    auto boolean=[](bool value){return value?"true":"false";};
    string result="\"id\":"+q(s.id)+",\"title\":"+q(s.title)+",\"primary\":"+q(s.primary)+
        ",\"rail\":"+q(s.rail)+",\"duration_s\":"+n(s.duration_s)+
        ",\"default_rail\":"+q(s.default_rail)+",\"default_coverage_s\":"+n(s.default_coverage_s)+
        ",\"epoch\":"+q(s.epoch)+",\"coverage_s\":"+n(s.coverage_s)+",\"count\":"+n(s.count)+
        ",\"view\":"+q(s.view)+",\"reference\":"+q(s.reference)+",\"hint\":"+q(s.hint)+",\"pilot_ship\":"+q(s.pilot_ship)+
        ",\"altitude_km\":"+n(s.altitude_km)+",\"fit_hulls\":"+boolean(s.fit_hulls)+
        ",\"orbit_only\":"+boolean(s.orbit_only)+
        ",\"rail_threads\":"+std::to_string(s.rail_threads)+
        ",\"allow_ship_selection\":"+boolean(s.allow_ship_selection)+
        ",\"allow_personal_ships\":"+boolean(s.allow_personal_ships);
    const auto& t=s.transfer;
    if (!t.target.empty()) result+=",\"transfer\":{\"target\":"+q(t.target)+",\"days\":"+n(t.days)+
        ",\"altitude_km\":"+n(t.altitude_km)+",\"capture\":"+boolean(t.capture)+",\"optimize\":"+boolean(t.optimize)+
        ",\"torch\":"+boolean(t.torch)+",\"boost_days\":"+n(t.boost_days)+",\"brake_days\":"+n(t.brake_days)+"}";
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
            if (row.object.count("rail_threads")) {
                const double threads=row.at("rail_threads").numeric();
                require(threads==0. || threads==1. || threads==2. || threads==3. || threads==4. || threads==6.);
                choice.rail_threads=static_cast<unsigned>(threads);
            }
            if (row.object.count("orbit_only")) {
                const auto type=row.at("orbit_only").kind;
                require(type=='t' || type=='f');
                choice.orbit_only=type=='t';
            }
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
        if (item.object.count("end_thrust_n")) {
            node.end_thrust_n=item.at("end_thrust_n").numeric();
            require(node.end_thrust_n>=0. && node.duration_s>0.);
        }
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
            (node.end_thrust_n>=0.?",\"end_thrust_n\":"+n(node.end_thrust_n):"")+
            ",\"vector\":"+list(node.vector,n)+"}";
    });
}

// JSON fields shared by the forecast and proposal replies. The legacy
// primary-relative points remain available alongside the absolute SI states.
string trajectory_fields(const Craft& c,const std::vector<Sample>& samples,bool draft,bool fitted=false) {
    auto path=[&](const char* kind,Row Sample::*row,Row Sample::*primary){
        std::vector<Sample> prefix;
        const bool clipped=row==&Sample::baseline && !samples.empty() && !samples.back().has_baseline;
        if (clipped) {
            for (const auto& s:samples) {
                if (!s.has_baseline) break;
                prefix.push_back(s);
            }
        }
        const auto& source=clipped?prefix:samples;
        const auto points=list(source,[&](const Sample& s){
            Vec3 xyz;
            for (int j=0;j<3;++j) xyz[j]=(s.*row)[j]-(s.*primary)[j];
            return list(xyz,n);
        });
        return "{\"id\":"+q(c.body.id)+",\"origin\":"+q(c.primary)+",\"kind\":"+q(kind)+
            ",\"points_m\":"+points+",\"states\":"+list(source,[&](const Sample& s){return list(s.*row,n);})+"}";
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
    if (!samples.empty() && !samples.front().watched_masses.empty()) {
        result+=",\"watched_masses_kg\":{";
        const auto& members=samples.front().watched_masses;
        for (size_t i=0;i<members.size();++i) {
            if (i) result+=',';
            result+=q(members[i].first)+":"+list(samples,[&](const Sample& s){return n(s.watched_masses.at(i).second);});
        }
        result+='}';
    }
    if (!samples.empty() && !samples.front().fleet_context.empty())
        result+=",\"draft_states\":"+references(&Sample::fleet_context);
    return result;
}
string branches_json(const std::vector<orbit_planner::Branch>& branches) {
    return list(branches,[](const auto& b) {
        using orbit_planner::Root;
        return "{\"revolutions\":"+std::to_string(b.revolutions)+",\"prograde\":"+(b.prograde?"true":"false")+
            ",\"long_way\":"+(b.long_way?"true":"false")+",\"root\":"+
            q(b.root==Root::Left?"left":b.root==Root::Right?"right":b.root==Root::Tangent?"tangent":"single")+"}";
    });
}

string window_json(const MeetingWindow& w) {
    return "{\"epoch_s\":"+n(w.epoch)+",\"allowance_m_s\":"+n(w.allowance)+
        ",\"departures_s\":"+list(w.departures,n)+",\"arrivals_s\":"+list(w.arrivals,n)+
        ",\"rows_done\":"+std::to_string(w.rows_done)+
        ",\"best\":{\"min_dv\":"+std::to_string(w.picks[0])+",\"earliest\":"+std::to_string(w.picks[1])+
        ",\"shortest\":"+std::to_string(w.picks[2])+",\"balanced\":"+std::to_string(w.picks[3])+"}"+
        ",\"cells\":"+list(w.cells,[](const auto& cell){
            string data="{\"status\":"+q(cell.status)+",\"departure_s\":"+n(cell.departure)+",\"arrival_s\":"+n(cell.arrival);
            if (cell.status=="estimate" || cell.status=="budget")
                data+=",\"delta_v_m_s\":"+n(cell.dv)+",\"fuel_kg\":"+n(cell.fuel)+",\"turns\":"+std::to_string(cell.turns);
            return data+"}";
        })+"}";
}

string progress_json(const SearchStatus& s) {
    return "{\"done\":"+string(s.done?"true":"false")+",\"stopped\":"+(s.stopped?"true":"false")+
        ",\"timed_out\":"+(s.timed_out?"true":"false")+",\"elapsed_s\":"+n(s.elapsed_s)+
        ",\"examined\":"+std::to_string(s.examined)+",\"attempted\":"+std::to_string(s.attempted)+
        ",\"omitted_ships\":"+std::to_string(s.omitted_ships)+
        ",\"members\":"+std::to_string(s.members)+",\"completed\":"+std::to_string(s.completed)+
        ",\"checking_contacts\":"+(s.checking_contacts?"true":"false")+
        (s.window ? ",\"window\":"+window_json(*s.window) : "")+
        ",\"rejected\":{\"budget\":"+std::to_string(s.rejected_budget)+",\"contacts\":"+std::to_string(s.rejected_contact)+
        ",\"geometry\":"+std::to_string(s.rejected_geometry)+",\"correction\":"+std::to_string(s.rejected_correction)+"}"+
        ",\"workers\":"+std::to_string(s.workers)+",\"reviewed\":"+std::to_string(s.reviewed)+",\"choices\":"+list(s.choices,[](const Choice& c) {
            return "{\"departure_s\":"+n(c.departure)+",\"arrival_s\":"+n(c.arrival)+
                ",\"delta_v_m_s\":"+n(c.dv)+",\"fuel_kg\":"+n(c.fuel)+",\"method\":"+q(c.method)+
                ",\"route\":"+list(c.route,[](const auto& id){return q(id);})+
                ",\"branches\":"+branches_json(c.branches)+"}";
        })+"}";
}

string preview_json(const Craft& c,const Proposal& p) {
    string splits="{\"base\":"+nodes_json(p.base_impulses,0.)+",\"draft\":"+nodes_json(p.draft_impulses,0.)+
                  ",\"ideal\":"+nodes_json(p.ideal_impulses,0.)+",\"references\":{";
    for (const auto& [id,nodes]:p.reference_impulses) {
        if (nodes.empty()) continue;
        if (splits.back()!='{') splits+=',';
        splits+=q(id)+":"+nodes_json(nodes,0.);
    }
    splits+="}}";
    const auto encounters=list(p.encounters,[](const Encounter& e){
        return "{\"id\":"+q(e.id)+",\"time_s\":"+n(e.time_s)+",\"altitude_m\":"+n(e.altitude_m)+
                ",\"speed_m_s\":"+n(e.speed_m_s)+",\"turn_rad\":"+n(e.turn_rad)+
                ",\"required_turn_rad\":"+n(e.estimate.turn_rad)+",\"max_turn_rad\":"+n(e.estimate.maximum_rad)+
                ",\"vinf_mismatch_m_s\":"+n(e.estimate.mismatch_m_s)+"}";
    });
    return "{\"token\":"+q(p.token)+",\"plan_id\":"+q(p.plan_id)+",\"revision\":"+n(p.revision)+
        ",\"effective_s\":"+n(p.boundary_s)+",\"end_s\":"+n(p.end_s)+",\"fuel_kg\":"+n(p.fuel_kg)+
        ",\"total_fuel_kg\":"+n(p.total_fuel_kg)+",\"mass_after_kg\":"+n(p.remaining_kg+c.dry_mass_kg)+
        ",\"remaining_kg\":"+n(p.remaining_kg)+
        ",\"delta_v_m_s\":"+n(p.delta_v_m_s)+",\"miss_m\":"+n(p.miss_m)+
        ",\"relative_speed_m_s\":"+n(p.relative_speed_m_s)+",\"altitude_m\":"+n(p.altitude_m)+
        ",\"clearance_m\":"+n(p.clearance_m)+",\"velocity_error_m_s\":"+n(p.velocity_error_m_s)+
        ",\"minimum_estimate_m_s\":"+n(p.minimum_estimate)+",\"earliest_estimate_s\":"+n(p.earliest_estimate)+
        ",\"available_dv_m_s\":"+n(p.available_dv)+",\"affordable\":"+n(p.affordable)+
        ",\"limited_baseline\":"+(p.limited_baseline?"true":"false")+
        ",\"contact_mode\":"+q(avoidance_name(p.avoidance))+
        ",\"omitted_ships\":"+std::to_string(p.omitted_ships)+
        ",\"torch\":"+(p.torch?"true":"false")+",\"boost_end_s\":"+n(p.boost_end_s)+
        ",\"brake_start_s\":"+n(p.brake_start_s)+",\"boost_n\":"+n(p.boost_n)+
        ",\"brake_n\":"+n(p.brake_n)+",\"turn_rad\":"+n(p.turn_rad)+
        ",\"encounters\":"+encounters+",\"candidates\":"+n(p.candidates)+
        ",\"method\":"+q(p.method)+",\"branches\":"+branches_json(p.branches)+
        ",\"nodes\":"+nodes_json(p.nodes,p.boundary_s)+",\"impulses\":"+splits+","+
        trajectory_fields(c,p.samples,true,p.kind=="fit")+"}";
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

#include "flight_addon.hpp"

class Game final:public Application
#ifdef ORBIT_QUERY_BLOCKS_V1
    ,public QueryBlocks,public OrbitAdvance
#endif
{
    AppContext context;
    CoastMethod orbital=nullptr;
    Scenes scenes;
    Deployment current;
    FlightAddon combat;
    std::unique_ptr<Planner> planner;
    Sketch sketch;
    std::unique_ptr<Forecast> prediction;
    std::unique_ptr<ForecastStream> stream;
    void cancel_forecast() {
        stream.reset();
        prediction.reset();
        sky_cursor.reset();
    }
    std::unique_ptr<World> sky;
    struct SkyCursor {
        double start{},end{};
        size_t intervals{},index{};
    };
    std::optional<SkyCursor> sky_cursor;
    Craft forecast_craft;
    std::uint64_t forecast_serial{};
    Craft pending;
    double effective{};
    std::optional<Rig> rig;

    AppResult replace(Host& host,Deployment next) {
        require(!next.scene.orbit_only || orbital);
        auto local=std::move(next.rig);
        next.spec.contacts=context.defaults.contacts;
        next.spec.jolt_executable=context.defaults.jolt_executable;
        // An older SDK only accepts one Rail thread. Its loader does not
        // bind the optional acceleration service.
        if (!orbital) next.spec.gravity_threads=1;
        next.scene.rail_threads=next.spec.gravity_threads;
        Host staged(next.spec,std::move(next.bodies));
        staged.load(context.controllers);
        if (!local) {
            for (const auto& [id,ship]:next.ships) {
                auto rates=ship.max_rate_deg_s;
                for (double& rate:rates) rate*=0.017453292519943295;
                staged.set_rotation_limits(staged.handle(id),{ship.max_torque_nm,rates,ship.delay_s});
            }
        }
        FlightAddon addon;
        if (!local) addon.bind(context,staged,next);
        const auto& scene=next.scene;
        string result="{"+metadata(scene)+",\"planning\":"+planning_settings()+",\"level\":"+q(scene.id)+",\"pilot\":"+q(next.pilot)+
            ",\"target\":"+q(next.target)+",\"focus\":"+q(next.focus)+
            ",\"supports_orbit_only\":"+(orbital && !local?"true":"false")+
            (addon.module?",\"combat_protocol\":2":"")+
            (addon.missiles?",\"missile_api\":1":"")+
            (addon.fault.empty()?"":",\"combat_fault\":"+q(addon.fault))+
            (local?",\"dock\":"+rig_json(*local):"")+"}";
        auto fresh=std::make_unique<Planner>();
        sketch.cancel();
        cancel_forecast();
        sky.reset();
        host=std::move(staged);
        current=std::move(next);
        combat=std::move(addon);
        rig=std::move(local);
        planner=std::move(fresh);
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

    Proposal preview(Host& host,const Craft& craft,const Json& args,string& job) {
        const auto& mode=args.at("mode").string();
        const auto start=args.at("effective_s").numeric();
        const auto number=[&](const char* key,double fallback=0.) {
            if (!args.object.count(key)) return fallback;
            const auto value=args.at(key).numeric();
            require(value>=0. && std::isfinite(value));
            return value;
        };
        const auto flag=[&](const char* key,bool fallback=false) {
            if (!args.object.count(key)) return fallback;
            const auto kind=args.at(key).kind;
            require(kind=='t' || kind=='f');
            return kind=='t';
        };
        const auto objective=args.object.count("objective")?args.at("objective").string():"min_dv";
        require(objective=="min_dv" || objective=="earliest" || objective=="shortest" || objective=="balanced");
        const auto avoidance=[&] {
            if (!args.object.count("contact_mode")) return default_avoidance;
            const auto& value=args.at("contact_mode").string();
            for (auto mode:avoidance_modes) if (value==avoidance_name(mode)) return mode;
            throw std::invalid_argument("Invalid search settings");
        };
        const auto controls=[&] {
            orbit_planner::SearchOptions options;
            using orbit_planner::Objective;
            options.objective=objective=="shortest" ? Objective::Shortest : objective=="balanced" ?
                Objective::Balanced : objective=="earliest" ? Objective::Earliest : Objective::DeltaV;
            auto count=[&](const char* key,double fallback){
                const auto v=number(key,fallback);
                require(std::floor(v)==v && v<=9007199254740991.);
                return static_cast<std::size_t>(v);
            };
            auto& arcs=options.arcs;
            arcs.min_revs=count("min_revs",0);
            if (args.object.count("max_revs")) arcs.max_revs=count("max_revs",0);
            arcs.prograde=flag("prograde",true);
            arcs.retrograde=flag("retrograde");
            arcs.both_roots=flag("both_roots",true);
            options.min_altitude_m=number("min_altitude_m");
            options.density=count("density",1);
            options.results=count("results",1);
            options.workers=count("workers",0);
            options.continuous=flag("continuous");
            options.budget_s=number("compute_s",mode=="journey"?70.:20.);
            if (!(arcs.prograde || arcs.retrograde) || (arcs.max_revs && *arcs.max_revs<arcs.min_revs) ||
                !options.density || options.density>9007199254740991ULL/128 || !options.results ||
                options.workers>orbit_planner::max_workers)
                throw std::invalid_argument("Invalid search settings");
            return options;
        };
        if (mode=="journey") {
            if (current.spec.mode!=Mode::Rail || current.spec.rail_sha256.empty())
                throw std::invalid_argument("Missing transfer Rail");
            if (!host.passive()) throw std::invalid_argument("Active flight controls");
            Journey j;
            j.background=current.spec;
            j.coverage_s=current.scene.end_s();
            j.target=args.at("target_id").string();
            j.departure_s=start;
            j.flight_s=args.at("flight_s").numeric();
            j.altitude_m=args.at("altitude_m").numeric();
            j.min_flight_s=number("min_flight_s");
            j.max_flight_s=number("max_flight_s");
            j.wait_s=number("wait_s",-1.);
            j.max_dv_m_s=number("budget_m_s",-1.);
            j.reserve_kg=number("reserve_kg");
            j.earliest=objective=="earliest";
            j.correction_fraction=number("correction_fraction");
            j.torch=flag("torch");
            j.burn_duration_s=number("burn_duration_s");
            j.brake_duration_s=number("brake_duration_s");
            j.thrust_n=number("thrust_n");
            j.acceleration_m_s2=number("acceleration_m_s2");
            j.capture=flag("capture");
            j.finite=flag("finite");
            j.optimize=flag("optimize");
            j.auto_via=flag("auto_via");
            j.search=controls();
            j.avoidance=avoidance();
            auto count_assists=[&](const char* key,std::size_t fallback,std::size_t max) {
                const double x=number(key,fallback);
                if (x!=std::floor(x) || x>max) throw std::invalid_argument("Invalid assist settings");
                return static_cast<std::size_t>(x);
            };
            auto& assists=j.assists;
            assists.minimum=count_assists("min_assists",1,6);
            assists.maximum=count_assists("max_assists",2,6);
            assists.min_altitude_m=number("flyby_floor_m",assists.min_altitude_m);
            j.search.beam_width=count_assists("beam_width",4,64);
            if (!j.search.beam_width || assists.maximum<assists.minimum)
                throw std::invalid_argument("Invalid assist settings");
            const auto parent=[&](const string& id) {
                const auto it=current.primaries.find(id);
                return it==current.primaries.end() ? current.central_body : it->second;
            };
            std::vector<string> allowed;
            if (j.auto_via && args.object.count("assist_bodies")) {
                const auto& selected=args.at("assist_bodies");
                require(selected.kind=='a' && !selected.array.empty());
                for (const auto& item:selected.array) allowed.push_back(item.string());
            }
            const auto bodies=host.specification();
            const auto options_for=[&](const string& primary) {
                auto options=assists;
                options.center=parent(j.target)==primary ? primary : current.central_body;
                for (const auto& b:bodies)
                    if (b.radius_m>0. && b.gravity_mass_kg>0. && host.fixed_mass(b.id) &&
                        parent(b.id)==options.center && b.id!=j.target && b.id!=options.center)
                        options.bodies.push_back(b.id);
                if (!allowed.empty()) {
                    std::vector<string> subset;
                    for (const auto& id:allowed)
                        if (std::find(options.bodies.begin(),options.bodies.end(),id)!=options.bodies.end())
                            subset.push_back(id);
                    if (!args.object.count("members") && subset.size()!=allowed.size())
                        throw std::invalid_argument("No intermediate bodies available");
                    options.bodies=std::move(subset);
                }
                if (j.auto_via && options.bodies.empty() && !options.minimum) options.maximum=0;
                return options;
            };
            const auto& via=args.at("via");
            require(via.kind=='a' && via.array.size()<=6 && (!j.auto_via || via.array.empty()));
            for (const auto& body:via.array) j.via.push_back(body.string());
            if (args.object.count("members")) {
                const auto& requested=args.at("members");
                require(flag("background") && requested.kind=='a' && !requested.array.empty() &&
                        requested.array.size()<=current.ships.size());
                std::vector<Craft> members;
                for (const auto& item:requested.array) {
                    const auto& id=item.at("id").string();
                    const auto& ship=current.ships.at(id);
                    const auto handle=host.handle(id);
                    require(handle.generation==item.at("generation").numeric());
                    const auto& primary=current.primaries.at(id);
                    if (!j.departure_options.count(primary)) j.departure_options.emplace(primary,options_for(primary));
                    require(combat.manual(id));
                    members.push_back({handle,primary,ship.dry_kg,ship.isp_s,ship.thrust_n});
                }
                require(members.front().body.id==craft.body.id);
                job=planner->start_formation(host,std::move(members),std::move(j));
                return {};
            }
            assists=options_for(craft.primary);
            if (j.auto_via && assists.bodies.empty() && assists.minimum)
                throw std::invalid_argument("No intermediate bodies available");
            if (flag("background")) {
                job=planner->start_search(host,craft,std::move(j));
                return {};
            }
            return planner->journey(host,craft,j);
        }
        if (mode=="fleet") {
            const auto& f=current.scene.fleet;
            require(f.duration>0. && start==f.delay);
            std::vector<Craft> ships;
            for (const auto& [id,s]:current.ships) {
                require(combat.manual(id));
                ships.push_back({host.handle(id),current.primaries.at(id),s.dry_kg,s.isp_s,s.thrust_n});
            }
            return planner->fleet(host,craft,ships,f.delay,f.duration,f.thrust,f.stop);
        }
        if (mode=="abort") return planner->abort(host,craft,start);
        if (mode=="circularize") {
            const auto cap=number("budget_m_s",-1.), reserve=number("reserve_kg");
            auto result=planner->transfer(host,craft,args.at("altitude_m").numeric(),start);
            if ((cap>=0. && result.delta_v_m_s>cap+1.e-6) || result.remaining_kg<reserve-1.e-7)
                throw std::invalid_argument("Circular transfer exceeds budget");
            return result;
        }
        if (mode=="rendezvous") {
            const auto& id=args.at("target_id").string();
            if (id==craft.body.id || !current.ships.count(id) || current.primaries.at(id)!=craft.primary)
                throw std::invalid_argument("Invalid meeting target");
            Meeting meet;
            meet.departure_s=start;
            meet.min_flight_s=number("min_flight_s");
            meet.wait_s=number("wait_s");
            meet.finite=flag("finite");
            meet.search=controls();
            meet.avoidance=avoidance();
            meet.max_dv_m_s=number("budget_m_s",-1.);
            meet.reserve_kg=number("reserve_kg");
            meet.cutoff_s=current.scene.end_s();
            meet.match_velocity=flag("match_velocity",true);
            meet.earliest=objective=="earliest";
            meet.window_only=flag("window_only");
            require(!meet.window_only || flag("background"));
            if (args.object.count("velocity_m_s")) {
                const auto& v=args.at("velocity_m_s");
                require(v.kind=='a' && v.array.size()==3);
                for (int axis=0;axis<3;++axis) meet.velocity_m_s[axis]=v.array[axis].numeric();
            }
            const double clearance=args.at("clearance_m").numeric(),duration=args.at("flight_s").numeric();
            if (flag("background")) {
                job=planner->start_search(host,craft,RendezvousTask{meet,id,clearance,duration});
                return {};
            }
            return planner->rendezvous(host,craft,host.handle(id),clearance,duration,meet);
        }
        const auto horizon=args.at("horizon_s").numeric();
        auto nodes=parse_nodes(args.at("nodes"),start);
        if (mode=="fit") return planner->fit(host,craft,std::move(nodes),start,horizon);
        require(mode=="manual");
        return planner->manual(host,craft,std::move(nodes),start,horizon,current.scene.end_s());
    }

    AppResult advance(Host& host,double end,double seek=0.) {
        const double limit=current.scene.end_s();
        if (limit>0.) {
            end=std::min(end,limit);
            seek=std::min(seek,limit);
        }
        require(std::isfinite(end) && end>=host.time_s());
        planner->invalidate();
        cancel_forecast();
        if (combat.running) {
            const bool stop=combat.advance(host,*planner,current.spec.window_s,end,seek);
            const bool done=stop || (limit>0. && host.time_s()>=limit);
            return {"{\"time_s\":"+n(host.time_s())+",\"finished\":"+(done?"true":"false")+"}",{}};
        }
        const auto progress=advance_flight(host,*planner,current.spec.window_s,end,seek,
            current.scene.orbit_only?orbital:&Host::coast_to);
        const bool done=progress.coverage_end || (limit>0. && progress.time_s>=limit);
        return {"{\"time_s\":"+n(progress.time_s)+",\"finished\":"+(done?"true":"false")+"}",{}};
    }

    AppResult forecast_page(const Host& host,string* bytes,const Status* flight=nullptr,const string& watched="") {
        if (stream) {
            require(bytes);
            auto page=stream->poll(host);
            *bytes=std::move(page.bytes);
            string out="{\"cursor\":"+std::to_string(forecast_serial)+",\"progress\":"+n(page.progress)+
                 ",\"more\":"+(page.more?"true":"false")+",\"packed\":1,\"count\":"+std::to_string(page.samples)+
                 ",\"gaps\":"+std::to_string(page.gaps);
            if (flight) out+=",\"nodes\":"+nodes_json(flight->nodes,0.)+watched;
            if (!page.more) stream.reset();
            return {out+"}",{}};
        }
        require(bool(prediction));
        prediction->validate(host);
        auto page=prediction->next();
        const bool more=!prediction->done();
        string out="{\"cursor\":"+std::to_string(forecast_serial)+",\"progress\":"+n(prediction->progress())+
                   ",\"more\":"+(more?"true":"false");
        if (flight) out+=",\"nodes\":"+nodes_json(flight->nodes,0.)+watched;
        if (!page.empty()) out+=","+trajectory_fields(forecast_craft,page,false);
        if (!more) prediction.reset();
        return {out+"}",{}};
    }

    static size_t segments(const Json& args,size_t fallback) {
        if (!args.object.count("intervals")) return fallback;
        const auto count=args.at("intervals").numeric();
        require(count>=1. && count==std::floor(count) && count<=9007199254740991.);
        return static_cast<size_t>(count);
    }

    World& sky_world() {
        require(current.spec.mode==Mode::Rail);
        if (!sky) {
            // No overlay particles. One accepted interval exposes the entire
            // verified Hermite map without integrating a fleet or fitting conics.
            auto spec=current.spec;
            spec.contacts=false;
            spec.window_s=current.scene.coverage_s;
            auto world=std::make_unique<World>(spec);
            world->advance_to(current.scene.coverage_s);
            sky=std::move(world);
        }
        return *sky;
    }

    // The period inferred from an instantaneous state is a step-size hint.
    // Locate the requested angular travel in the actual body/parent Rail.
    static double orbit_end(World& source,size_t body,size_t parent,double start,
                            double limit,double turns) {
        const auto initial=source.sample({start}).front();
        const auto specs=source.specification();
        const auto mu=6.67430e-11*(specs[body].gravity_mass_kg+specs[parent].gravity_mass_kg);
        const auto difference=[&](size_t k){return initial[body][k]-initial[parent][k];};
        const auto radius=std::hypot(difference(0),difference(1),difference(2));
        const auto speed=std::hypot(difference(3),difference(4),difference(5));
        if (!(radius>0. && mu>0.)) return limit;
        const auto inverse=2./radius-speed*speed/mu;
        if (!(inverse>0.)) return limit;
        const auto period=2.*std::acos(-1.)/std::sqrt(mu*inverse*inverse*inverse);
        if (!(period>0. && std::isfinite(period))) return limit;
        const auto direction=[&](double t) {
            const auto rows=source.sample({t}).front();
            Vec3 r{};
            for (int k=0;k<3;++k) r[k]=rows[body][k]-rows[parent][k];
            const double distance=std::hypot(r[0],r[1],r[2]);
            require(distance>0.);
            for (double& x:r) x/=distance;
            return r;
        };
        const auto angle=[](Vec3 u,Vec3 v) {
            return std::atan2(std::hypot(u[1]*v[2]-u[2]*v[1],u[2]*v[0]-u[0]*v[2],u[0]*v[1]-u[1]*v[0]),
                              u[0]*v[0]+u[1]*v[1]+u[2]*v[2]);
        };
        const auto goal=turns*2.*std::acos(-1.);
        auto prior=direction(start);
        double swept=0.,t=start;
        while (t<limit) {
            double next=std::min(limit,t+period/48.);
            require(next>t);
            auto current=direction(next);
            auto delta=angle(prior,current);
            while (delta>.25) {
                next=t+.5*(next-t);
                require(next>t);
                current=direction(next);
                delta=angle(prior,current);
            }
            if (swept+delta>=goal) {
                double lo=t,hi=next;
                for (int i=0;i<40;++i) {
                    const double mid=lo+.5*(hi-lo);
                    if (mid==lo || mid==hi) break;
                    if (swept+angle(prior,direction(mid))<goal) lo=mid;
                    else hi=mid;
                }
                return hi;
            }
            swept+=delta;
            prior=current;
            t=next;
        }
        return limit;
    }

    // Stateless display pages can be abandoned or replaced independently of
    // prediction cursors. The reference bodies share the target's epochs,
    // even when their own displayed curves end earlier.
    AppResult sky_paths(const Json& args) {
        auto& source=sky_world();
        const auto ids=source.state().ids;
        const auto& paths=args.at("paths");
        const auto& refs=args.at("references");
        const double start=args.at("start_s").numeric();
        require(std::isfinite(start) && start>=0. && start<current.scene.end_s() &&
                paths.kind=='a' && !paths.array.empty() && paths.array.size()<=ids.size() &&
                refs.kind=='a' && refs.array.size()<=3);
        auto index=[&](const string& id) {
            const auto it=std::find(ids.begin(),ids.end(),id);
            require(it!=ids.end());
            return static_cast<size_t>(it-ids.begin());
        };
        std::vector<size_t> references;
        for (const auto& ref:refs.array) references.push_back(index(ref.string()));
        size_t remaining=18000/(1+references.size());
        string data="{\"paths\":[";
        bool comma=false;
        for (const auto& path:paths.array) {
            if (!remaining) break;
            const auto& id=path.at("id").string();
            const auto slot=index(id);
            const auto span=path.at("horizon_s").numeric();
            auto end=std::min(start+span,current.scene.end_s());
            const auto count=segments(path,1);
            const auto offset=path.at("offset").numeric();
            if (path.object.count("turns") && offset==0.) {
                const auto turns=path.at("turns").numeric();
                require(std::isfinite(turns) && turns>0.);
                const auto parent=current.primaries.find(id);
                const auto& center=parent==current.primaries.end()?current.central_body:parent->second;
                require(center!=id);
                end=orbit_end(source,slot,index(center),start,current.scene.end_s(),turns);
            } else if (path.object.count("end_s")) {
                end=std::min(path.at("end_s").numeric(),current.scene.end_s());
            }
            require(std::isfinite(span) && end>start && start+(end-start)/count>start &&
                    offset>=0. && offset==std::floor(offset) && offset<=count);
            const auto first=static_cast<size_t>(offset);
            const auto stop=std::min(first+remaining,count+1);
            std::vector<size_t> slots{slot};
            for (auto ref:references)
                if (std::find(slots.begin(),slots.end(),ref)==slots.end()) slots.push_back(ref);
            std::vector<string> columns(slots.size());
            // Keep temporary World::sample storage bounded for large catalogs.
            const size_t batch=std::max<size_t>(1,20000/ids.size());
            for (auto i=first;i<stop;) {
                std::vector<double> times;
                for (;i<stop && times.size()<batch;++i)
                    times.push_back(i==count ? end : start+(end-start)*(double(i)/count));
                const auto frames=source.sample(times);
                for (size_t k=0;k<slots.size();++k) {
                    auto& column=columns[k];
                    for (size_t f=0;f<frames.size();++f) {
                        if (!column.empty()) column+=',';
                        column+=n(times[f]);
                        for (const auto x:frames[f][slots[k]]) column+=','+n(x);
                    }
                }
            }
            if (comma) data+=',';
            comma=true;
            data+="{\"id\":"+q(id)+",\"next\":"+std::to_string(stop)+",\"end_s\":"+n(end)+",\"states\":{";
            for (size_t k=0;k<slots.size();++k) {
                if (k) data+=',';
                data+=q(ids[slots[k]])+":["+columns[k]+"]";
            }
            data+="}}";
            remaining-=stop-first;
        }
        return {data+"]}",{}};
    }

    AppResult ephemeris(const Host& host,const Json& args,bool continuation=false) {
        sky_world();
        const auto ids=sky->state().ids;
        const auto batch=20000/std::max<size_t>(1,ids.size());
        require(batch>1);
        SkyCursor automatic;
        const bool paged=continuation || (args.object.count("paged") && args.at("paged").kind=='t');
        if (!continuation) {
            const auto start=host.time_s(),span=args.at("horizon_s").numeric();
            const auto end=std::min(start+span,current.scene.end_s());
            require(end>start && span>0. && std::isfinite(span));
            automatic={start,end,std::min<size_t>(256,batch-1),0};
            if (paged) {
                automatic.intervals=segments(args,automatic.intervals);
                require(start+(end-start)/automatic.intervals>start);
                cancel_forecast();
                sky_cursor=automatic;
                ++forecast_serial;
            }
        }
        auto cursor=paged ? sky_cursor.value() : automatic;
        require(cursor.start==host.time_s());
        std::vector<double> times;
        while (cursor.index<=cursor.intervals && times.size()<batch) {
            const auto i=cursor.index++;
            times.push_back(i==cursor.intervals ? cursor.end :
                cursor.start+(cursor.end-cursor.start)*(double(i)/cursor.intervals));
        }
        const auto frames=sky->sample(times);
        const bool more=cursor.index<=cursor.intervals;
        string data="{\"cursor\":"+std::to_string(forecast_serial)+",\"more\":"+(more?"true":"false")+
            ",\"progress\":"+n(double(cursor.index-1)/cursor.intervals)+",\"times_s\":"+list(times,n)+",\"reference_states\":{";
        for (size_t i=0;i<ids.size();++i) {
            if (i) data+=',';
            data+=q(ids[i])+":"+list(frames,[&](const auto& frame){ return list(frame.at(i),n); });
        }
        data+="}}";
        if (paged) {
            if (more) sky_cursor=cursor;
            else sky_cursor.reset();
        }
        return {std::move(data),{}};
    }

    AppResult process(Host& host,const string& verb,const Json& args,bool paused,string* bytes,Forecast::Sampler sampler,
                      const string& raw) {
        require(args.kind=='o');
        if (verb=="catalog") return {catalog(scenes,context.defaults.contacts,flight_settings(args)),{}};
        if (verb=="clock.advance") {
            require(!paused && !current.scene.id.empty() && !rig);
            return advance(host,args.at("until_s").numeric(),args.at("seek_s").numeric());
        }
        if (FlightAddon::reads(verb) || FlightAddon::writes(verb)) {
            require(!current.scene.id.empty() && !rig);
            auto response=combat.call(host,current,planner,verb,raw,args,paused);
            if (response.replaced) {
                cancel_forecast();
                sketch.cancel();
                pending={};
            }
            return response;
        }
        require(paused);
        if (verb=="sketch.cancel") {
            sketch.cancel();
            return {"{}",{}};
        }
        if (verb=="sketch.poll") {
            const auto result=sketch.poll(host,args.at("serial").numeric());
            if (!result.ready) return {"{\"ready\":false}",{}};
            return {"{\"ready\":true,\"isolated\":"+string(result.isolated?"true":"false")+
                ",\"points\":"+list(result.points,[](const SketchPoint& p) {
                    return "["+n(p.time)+","+list(p.craft,n)+","+list(p.primary,n)+","+list(p.reference,n)+"]";
                })+"}",{}};
        }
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
        if (verb=="orbit_only") {
            const auto value=args.at("enabled").kind;
            require(orbital && (value=='t' || value=='f'));
            const bool enabled=value=='t';
            if (enabled && combat.running) return {{},"演习使用 Jolt 实况接触，请先结束演习"};
            if (enabled!=current.scene.orbit_only) {
                cancel_forecast();
                planner->invalidate();
                current.scene.orbit_only=enabled;
            }
            return {enabled?"{\"orbit_only\":true}":"{\"orbit_only\":false}",{}};
        }
        if (verb=="step") {
            const double duration=args.at("duration_s").numeric();
            const double end=host.time_s()+duration;
            require(duration>0. && end>host.time_s() && std::isfinite(end));
            return advance(host,end);
        }
        if (verb=="sky.paths") return sky_paths(args);
        if (verb=="stations.preview" || verb=="stations.confirm") {
            const auto& members=args.at("members");
            require(members.kind=='a' && !members.array.empty() && members.array.size()<=64);
            std::vector<Craft> craft;
            for (const auto& entry:members.array) {
                const auto& id=entry.at("id").string();
                const auto& s=current.ships.at(id);
                auto h=host.handle(id);
                require(combat.manual(id) && entry.at("generation").numeric()==h.generation);
                craft.push_back({h,current.primaries.at(id),s.dry_kg,s.isp_s,s.thrust_n});
            }
            if (verb=="stations.confirm") {
                planner->accept_stations(host,craft,args.at("token").string(),args.at("confirmed").kind=='t');
                cancel_forecast();
                return {"{\"scheduled\":true}",{}};
            }
            auto components=[](const Json& v) {
                require(v.kind=='a' && v.array.size()==3);
                Vec3 result;
                for (int k=0;k<3;++k) {
                    result[k]=v.array[k].numeric();
                    require(std::isfinite(result[k]) && std::abs(result[k])<=1e7);
                }
                return result;
            };
            std::vector<Vec3> slots;
            if (args.object.count("slots_m")) {
                const auto& items=args.at("slots_m");
                require(items.kind=='a' && items.array.size()==craft.size());
                for (const auto& point:items.array) slots.push_back(components(point));
                require(slots.front()==Vec3{});
            }
            auto start=args.at("effective_s").numeric(),duration=args.at("duration_s").numeric();
            require(!current.scene.end_s() || start+duration<=current.scene.end_s());
            const auto checked=planner->stations(host,craft,slots,components(args.at("rtn_m_s")),start,duration);
            return {"{\"token\":"+q(checked.token)+",\"start_s\":"+n(checked.begin)+",\"finish_s\":"+n(checked.end)+
                ",\"slot_error_m\":"+n(checked.miss)+",\"ships\":"+list(checked.members,[](const auto& row){
                    return "{\"id\":"+q(row.id)+",\"dv_m_s\":"+n(row.dv)+",\"cost_kg\":"+n(row.cost)+
                        ",\"fuel_kg\":"+n(row.remaining)+",\"path\":"+list(row.path,[](const auto& v){return list(v,n);})+"}";
                })+"}",{}};
        }
        if (verb=="ephemeris") return ephemeris(host,args);
        if (verb=="forecast.next" || verb=="forecast.cancel") {
            require(args.at("cursor").numeric()==double(forecast_serial));
            if (verb=="forecast.next") return sky_cursor ? ephemeris(host,args,true) : forecast_page(host,bytes);
            cancel_forecast();
            return {"{}",{}};
        }
        if (verb=="formation.review" || verb=="formation.detail") {
            const auto& group=planner->formation_review(host,args.at("search_id").string(),verb=="formation.review");
            if (verb=="formation.detail") {
                const auto& id=args.at("body_id").string();
                const auto it=std::find_if(group.flights.begin(),group.flights.end(),
                    [&](const auto& row){return row.body.id==id;});
                require(it!=group.flights.end() && it->error.empty());
                return {"{\"body_id\":"+q(id)+",\"nodes\":"+nodes_json(it->nodes,0.)+
                    ",\"via\":"+list(it->via,q)+"}",{}};
            }
            auto rows=list(group.flights,[&](const MemberFlight& row){
                string data="{\"body_id\":"+q(row.body.id);
                if (!row.error.empty()) return data+",\"reason\":"+q(planning_error("journey",row.error).error)+"}";
                return data+",\"departure_s\":"+n(row.departure_s)+",\"arrival_s\":"+n(row.arrival_s)+
                    ",\"delta_v_m_s\":"+n(row.delta_v_m_s)+",\"fuel_kg\":"+n(row.fuel_kg)+
                    ",\"remaining_kg\":"+n(row.remaining_kg)+",\"altitude_m\":"+n(row.altitude_m)+"}";
            });
            return {"{\"token\":"+q(group.token)+",\"target\":"+q(group.target)+
                    ",\"altitude_m\":"+n(group.altitude_m)+",\"contact_mode\":"+q(avoidance_name(group.avoidance))+
                    ",\"capture\":"+(group.capture?"true":"false")+",\"flights\":"+rows+"}",{}};
        }
        if (verb=="formation.commit") {
            const auto& ids=args.at("approved");
            require(ids.kind=='a');
            std::vector<string> approved;
            for (const auto& item:ids.array) approved.push_back(item.string());
            planner->confirm_formation(host,args.at("search_id").string(),args.at("token").string(),
                                       args.at("confirmed").kind=='t',approved);
            cancel_forecast();
            return {"{\"approved\":"+list(approved,q)+"}",{}};
        }
        if (verb=="commit") {
            const auto s=planner->confirm(host,pending,args.at("token").string(),args.at("confirmed").kind=='t');
            cancel_forecast();
            return {"{\"body_id\":"+q(pending.body.id)+",\"revision\":"+n(s.revision)+
                ",\"plan_id\":"+q(s.plan_id)+",\"effective_s\":"+n(effective)+
                ",\"nodes\":"+nodes_json(s.nodes,0.)+"}",{}};
        }
        if (verb=="search.poll" || verb=="search.stop") {
            const auto s=planner->poll_search(host,args.at("search_id").string(),verb=="search.stop");
            if (!s.error.empty()) {
                auto result=planning_error(args.at("mode").string(),s.error);
                if (s.attempted) {
                    result.error+=" 已尝试 "+std::to_string(s.attempted)+" 条，预算淘汰 "+
                        std::to_string(s.rejected_budget)+"，接触 "+std::to_string(s.rejected_contact)+
                        "，几何 "+std::to_string(s.rejected_geometry)+"，数值修正 "+std::to_string(s.rejected_correction)+"。";
                }
                return result;
            }
            return {progress_json(s),{}};
        }
        if (verb=="search.cell") {
            const auto index=args.at("index").numeric();
            require(index>=0. && index<441. && std::floor(index)==index);
            const auto job=planner->review_cell(host,args.at("search_id").string(),static_cast<size_t>(index));
            return {"{\"search_id\":"+q(job)+"}",{}};
        }
        if (verb=="search.select") {
            const auto index=args.at("index").numeric();
            require(index>=0. && index<=9007199254740991. && std::floor(index)==index);
            auto plan=planner->select(host,args.at("search_id").string(),static_cast<size_t>(index));
            if (current.scene.end_s() && plan.end_s>current.scene.end_s()) {
                planner->invalidate();
                return {{},"计划超出本关模拟时长。"};
            }
            effective=plan.boundary_s;
            return {preview_json(pending,plan),{}};
        }
        const auto& id=args.at("body_id").string();
        const auto& ship=current.ships.at(id);
        if (verb=="preview" && !combat.manual(id))
            return {{},"舰船已失能或由无人机自动驾驶，请先检查战斗面板"};
        Craft c{host.handle(id),current.primaries.at(id),ship.dry_kg,ship.isp_s,ship.thrust_n};
        require(c.body.generation==args.at("generation").numeric());
        if (verb=="sketch") {
            const double boundary=args.at("effective_s").numeric();
            const double end=host.time_s()+args.at("horizon_s").numeric();
            require(!current.scene.end_s() || end<=current.scene.end_s());
            auto nodes=parse_nodes(args.at("nodes"),boundary);
            const auto& selected=args.at("selected").string();
            const auto& ref=args.at("reference").string();
            try {
                const auto serial=sketch.submit(host,current.spec,*planner,c,ref,selected,
                    std::move(nodes),boundary,end,sampler);
                return {"{\"serial\":"+std::to_string(serial)+"}",{}};
            } catch (const std::invalid_argument&) {
                // Temporary overlap or insufficient fuel is normal during a
                // drag. Report an unavailable drawing, never a flight error.
                return {"{\"ready\":true,\"points\":[]}",{}};
            }
        }
        if (verb=="maneuver.primary") {
            const auto& primary=args.at("primary_id").string();
            require(host.fixed_mass(primary) && !current.ships.count(primary));
            const auto bodies=host.specification();
            require(std::any_of(bodies.begin(),bodies.end(),[&](const auto& row){
                return row.id==primary && row.gravity_mass_kg>0.;
            }));
            const auto reply="{\"body_id\":"+q(id)+",\"primary\":"+q(primary)+"}";
            // A planning reference is not an instruction to retarget any
            // accepted force. Its reference is frozen on the original input.
            current.primaries.at(id)=primary;
            planner->invalidate();
            cancel_forecast();
            return {reply,{}};
        }
        if (args.object.count("watch")) {
            const auto& watched=args.at("watch");
            require(watched.kind=='a');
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
            auto span=args.at("horizon_s").numeric();
            require(span>0. && std::isfinite(span));
            if (current.scene.end_s()>0.) span=std::min(span,current.scene.end_s()-host.time_s());
            c.watch_all=args.object.count("all") && args.at("all").kind=='t';
            if (!c.watch_all)
                for (const auto& body:host.specification())
                    if (!current.ships.count(body.id)) c.watched.push_back(body.id);
            if (args.object.count("paged") && args.at("paged").kind=='t') {
                cancel_forecast();
                const auto flight=planner->status(host,c);
                const bool adaptive=args.object.count("adaptive") && args.at("adaptive").kind=='t';
                auto edges=flight.nodes;
                string watched=",\"watched_impulses\":{";
                bool first=true;
                for (const auto& [other,nodes]:planner->watched_nodes(c,host.time_s(),host.time_s()+span)) {
                    edges.insert(edges.end(),nodes.begin(),nodes.end());
                    std::vector<Node> impulses;
                    for (const auto& node:nodes) if (node.duration_s==0.) impulses.push_back(node);
                    if (impulses.empty()) continue;
                    if (!first) watched+=',';
                    first=false;
                    watched+=q(other)+":"+nodes_json(impulses,0.);
                }
                watched+='}';
                prediction=std::make_unique<Forecast>(host,c,span,segments(args,96),edges,adaptive,sampler);
                forecast_craft=c;
                ++forecast_serial;
                if (bytes) {
                    prediction->set_primaries(current.primaries);
                    watched+=",\"columns\":"+list(prediction->columns(),q);
                    stream=std::make_unique<ForecastStream>(std::move(prediction));
                }
                return forecast_page(host,bytes,&flight,watched);
            }
            return {"{"+trajectory_fields(c,forecast(host,c,span),false)+"}",{}};
        }
        require(verb=="preview");
        planner->invalidate();
        Proposal plan;
        string job;
        try {plan=preview(host,c,args,job);}
        catch (const std::exception& e) {
            planner->invalidate();
            return planning_error(args.at("mode").string(),e.what());
        }
        pending=c;
        if (!job.empty()) return {"{\"search_id\":"+q(job)+"}",{}};
        if (current.scene.end_s() && plan.end_s>current.scene.end_s()) {
            planner->invalidate();
            return {{},"计划超出本关模拟时长，请缩短计划或在主菜单调整时长。"};
        }
        effective=plan.boundary_s;
        return {preview_json(c,plan),{}};
    }

    AppResult planning_error(const string& mode,const string& message) {
            if (message=="Invalid, duplicate or already executed node ID")
                return {{},"节点编号重复、无效或与已执行的记录冲突，请用新的节点编号。"};
            if (message=="Already at target primary") return {{},"该船已经以目的地为主星。"};
            if (message=="Finish or cancel the previous trajectory") return {{},"该船已有未执行的机动，已保留原计划。"};
            if (message=="Invalid craft parameters") return {{},"该船的推进系统或质量参数不支持远航。"};
            if (message=="Search stopped") return {{},"已停止搜索，未提交任何新机动。"};
            if (message=="Jolt is required for maneuver previews") return {{},"机动复核需要 Jolt 接触服务。"};
            if (message=="Invalid search settings") return {{},"请检查圈数范围、方向、密度、并行航线数和返回数量。"};
            if (message=="Invalid assist settings") return {{},"请检查借力次数范围、最低飞掠高度和搜索宽度。"};
            if (message=="Reviewed winding changed") return {{},"修正后的实际绕行与候选分支不一致。请改变出发时刻或放宽圈数范围。"};
            if (message=="Meeting periapsis too low" || message=="Reviewed periapsis too low")
                return {{},"候选未达到最低近地点高度，请检查转移中心及高度设置。"};
            if (message=="Powered meeting did not converge" || message=="Finite burns overlap or exceed the allowed interval" ||
                message=="Insufficient time or fuel for finite thrust")
                return {{},"按额定推力无法完成这次交会。请延长在途时间或调整推力与燃料。"};
            if (message=="No Lambert branches") return {{},"当前窗口没有满足圈数、方向和近地点要求的解。可放宽约束或延长飞行时间。"};
            if (message=="Torch exceeds rated thrust") return {{},"所需推力超过额定值。请延长航程或加速、制动时间，或降低设定推力。"};
            if (message=="Torch exceeds budget") return {{},"持续推进所需的燃料或 Δv 超出预算。请检查比冲、燃料储备和推力设置。"};
            if (message=="Torch outside coverage") return {{},"火炬航程超出可用时间，请检查航程上限、模拟终点与星历覆盖。"};
            if (message=="Invalid torch durations" || message=="Invalid torch profile")
                return {{},"请检查火炬参数。加速与制动时长均须大于零，合计不能超过总航程。"};
            if (message=="Torch requires direct flight") return {{},"火炬模式仅支持直达，不能与借力、脉冲拟合或中途脉冲同时使用。"};
            if (message=="Torch acceleration range") return {{},"该加速度所需的质量比过大，请降低加速度或缩短航程。"};
            if (message=="Torch correction did not converge" || message=="Torch direction is singular")
                return {{},"火炬航线未收敛。可调整推力、起飞相位、航程或提高到达高度。"};
            if (mode=="manual" && message=="Insufficient propellant") return {{},"持续燃烧会耗尽推进剂。请缩短点火时长或降低推力。"};
            if (mode=="manual" && message=="Preview time budget exceeded") return {{},"长烧复核超时，请缩短预览跨度或分段规划。"};
            if (message=="Circular transfer exceeds budget") return {{},"转移至目标圆轨道所需的 Δv 或燃料超出预算。"};
            if (mode!="journey" && mode!="rendezvous") return {{},"预览未通过，请检查推力、燃料、轨迹接触与时间范围。"};
            if (message=="Preview time budget exceeded") return {{},"预算耗尽，尚无通过复核的方案。可增加计算秒数或填 0 不限时。"};
            if (message.find("Jolt detected contact")!=string::npos || message=="Meeting starts in contact")
                return {{},"轨迹与物体发生接触。请调整净距、到达高度或出发时刻。"};
            if (message=="Invalid fuel reserve") return {{},"保留燃料过多，没有足够的可用推进剂。"};
            if (message.rfind("Transfer budget: ",0)==0 || message.rfind("Meeting budget: ",0)==0)
                return {{},"估算最低 Δv / 可用上限（m/s） "+message.substr(message.find(": ")+2)+
                            "。请调整预算、保留燃料或时间窗口。"};
            if (message.find("exceeds budget")!=string::npos || message.find("Insufficient transfer mass")!=string::npos ||
                message=="Insufficient propellant") return {{},"修正或捕获后的总 Δv 超出可用预算。可尝试飞掠、改变窗口或选用更大余量的船。"};
            if (mode=="rendezvous") {
                if (message=="Invalid meeting target") return {{},"请选择同一主星下的另一艘动态飞船。"};
                if (message=="Invalid meeting window") return {{},"交会时间超出可用范围。请检查点火延迟与剩余时长。"};
                return {{},"近距交会未收敛。请检查目标距离、净距和末速，或扩大交会时间范围。"};
            }
            if (message=="Active flight controls") return {{},"请先解除姿态保持、持续跟踪和光压等活动控制，再搜索航线。"};
            if (message=="Missing transfer Rail") return {{},"请在主菜单「星历与时长」为本关选择包含出发天体和目的地的 .trk 星历。"};
            if (message=="Missing or repeated body on route" || message=="No intermediate bodies available")
                return {{},"请核对途经天体 ID 和轨道中心，或把最少借力次数设为 0 来比较直达。"};
            if (message.find("Missing transfer")!=string::npos || message=="Target has no surface")
                return {{},"星历中缺少可用目标、质量或天体表面半径。请检查所选星历。"};
            if (message.find("window")!=string::npos || message.find("coverage")!=string::npos)
                return {{},"没有落在剩余模拟时长内的可行窗口。确认出发等待和在途时间之和未越过终点。"};
            if (message.find("Finish or cancel")!=string::npos) return {{},"当前驾驶的飞船仍有未执行的机动，请等待完成或先确认终止。"};
            if (message.find("Reviewed")!=string::npos) return {{},"已找到候选，但实况分支的近拱点或捕获速度不满足要求。请启用中途修正或更换窗口。"};
            return {{},"候选航线未能收敛。请尝试其他出发日期、飞行时间或直达飞掠。"};
    }

public:
    explicit Game(const AppContext& ctx):context(ctx),scenes(ctx.assets) {}
    void destroy() noexcept override {delete this;}
    AppResult request(Host& host,const string& verb,const string& json,bool paused) noexcept override {
        return dispatch(host,verb,json,paused,nullptr,nullptr);
    }
#ifdef ORBIT_QUERY_BLOCKS_V1
    void bind_orbit_advance(Coast method) noexcept override { orbital=method; }
    AppResult block_query(Host& host,const string& verb,const string& json,bool paused,string& bytes,Sampler sampler) noexcept override {
        return dispatch(host,verb,json,paused,&bytes,sampler);
    }
#endif
    AppResult dispatch(Host& host,const string& verb,const string& json,bool paused,string* bytes,Forecast::Sampler sampler) noexcept {
        try {
            return process(host,verb,JsonParser(json).parse().at("args"),paused,bytes,sampler,json);
        } catch (...) {
            if (verb=="load") return {{},"关卡或船型无效，请检查星历完整性和初始间距。"};
            if (verb=="preview") return {{},host.contacts_enabled()?
                "预览未通过，请检查轨迹接触、推力、燃料、可达性和时间范围。":"机动预览需要 Jolt 接触服务。"};
            if (verb=="commit" || verb.rfind("search.",0)==0 || verb.rfind("formation.",0)==0)
                return {{},"状态已变化，请重新预览并确认当前计划。"};
            if (verb=="step") return {{},"无法推进，请检查剩余时间、控制输入和星历范围。"};
            if (verb=="stations.preview") return {{},"编队机动未通过，请检查同一主星、未执行计划、自动驾驶、推力、燃料与接触。"};
            if (verb=="stations.confirm") return {{},"复核已失效，请重新核对编队与机动。"};
            if (verb=="forecast" || verb=="forecast.next") {
                cancel_forecast();
                return {{},"预测中断，请检查当前状态、星历范围和采样间隔。"};
            }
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
        return {name,"{\"dynamic\":true,\"auxiliary\":"+string(it->second.auxiliary?"true":"false")+
            ",\"primary\":"+q(current.primaries.at(id))+
            ",\"ship_type\":"+q(it->second.id)+",\"model\":"+q(it->second.model)+","+params(it->second)+"}"};
    }
    bool permits(const string& command,const string& mod,const string& verb,const string& id) const override {
        if (command=="control.stream") return true;
        if (current.scene.id.empty() || rig) return false;
        if (command=="control.setpoint")
            return mod=="attitude" && (verb=="hold" || verb=="stop") && current.ships.count(id);
        if (command=="runtime_timing" || command=="clock.advance") return true;
        if (command=="app.query") return FlightAddon::reads(verb) || verb=="status" || verb=="search.poll" || verb=="formation.detail" ||
            verb=="sketch" || verb=="sketch.poll" || verb=="sketch.cancel" ||
            verb=="forecast" || verb=="forecast.next" ||
            verb=="forecast.cancel" || verb=="ephemeris" || verb=="sky.paths";
        if (command=="clock.step") return !combat.running && !current.scene.duration_s && !current.scene.orbit_only;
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
