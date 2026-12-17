#include "scenes.hpp"
#include "rail_metadata.h"

#include <algorithm>
#include <array>
#include <charconv>
#include <cmath>
#include <cstdint>
#include <cstdlib>
#include <fstream>
#include <limits>
#include <random>
#include <set>
#include <stdexcept>
#include <thread>
#include <utility>
#ifdef _WIN32
#include <windows.h>
#endif

namespace orbit_game {
namespace {
using namespace orbit;
using the_orbit_game_rail::Json;
using the_orbit_game_rail::JsonParser;
using Path=std::filesystem::path;
constexpr double pi=3.14159265358979323846;
constexpr double G=6.67430e-11;


void require(bool valid,const std::string& reason) {
    if (!valid) throw std::invalid_argument(reason);
}

bool contains(const std::vector<std::string>& ids,const std::string& id) {
    return std::find(ids.begin(),ids.end(),id)!=ids.end();
}

Json read_object(const Path& path) {
    require(!std::filesystem::is_symlink(path) && std::filesystem::is_regular_file(path),
            "Missing scenario resource "+path.filename().u8string());
    std::ifstream in(path,std::ios::binary|std::ios::ate);
    const std::streamoff size=in.tellg();
    require(size>0 && size<=1024*1024,"Invalid scenario document size");
    std::string bytes(static_cast<size_t>(size),'\0');
    require(bool(in.seekg(0).read(bytes.data(),size)),"Truncated scenario document");
    auto doc=JsonParser(bytes).parse();
    require(doc.kind=='o',"Expected a scenario object");
    return doc;
}

bool has(const Json& object,const std::string& key) {
    return object.object.count(key) && object.at(key).kind!='n';
}

std::string text(const Json& document,const std::string& key,const std::string& fallback="") {
    return has(document,key)?document.at(key).string():fallback;
}

bool flag(const Json& doc,const std::string& key,bool fallback=false) {
    if (!has(doc,key)) return fallback;
    const auto kind=doc.at(key).kind;
    require(kind=='t' || kind=='f',"Expected a boolean");
    return kind=='t';
}

int integer(const Json& value,int limit=100000) {
    const auto x=value.numeric();
    require(value.integer && x>=0 && x<=limit,"Invalid scenario integer");
    return static_cast<int>(x);
}

template<size_t N>
std::array<double,N> vector_of(const Json& value) {
    require(value.kind=='a' && value.array.size()==N,"Invalid scenario vector");
    std::array<double,N> out;
    for (size_t i=0;i<N;++i) out[i]=value.array[i].numeric();
    return out;
}

Json level_doc(const Path& directory,const std::vector<std::string>& ids,const std::string& id,
               std::set<std::string> chain={}) {
    // Only known catalog names can reach the filesystem. Inheritance replaces
    // one top-level field at a time, including explicit null for a removed pair.
    require(contains(ids,id) && chain.size()<64 && chain.insert(id).second,"Unknown or cyclic scenario");
    auto doc=read_object(directory/(id+".json"));
    require(doc.at("id").string()==id,"Level ID and filename disagree");
    if (has(doc,"extends")) {
        const auto& base=doc.at("extends").string();
        require(base.size()>5 && base.substr(base.size()-5)==".json","Invalid base level");
        auto parent=level_doc(directory,ids,base.substr(0,base.size()-5),std::move(chain));
        for (auto& entry:doc.object) parent.object[entry.first]=std::move(entry.second);
        doc=std::move(parent);
    }
    require(doc.at("schema").string()=="the_orbit_game.flight-level.v1","Unknown level schema");
    return doc;
}

Path external_rails() {
#ifdef _WIN32
    const auto n=GetEnvironmentVariableW(L"ORBIT_RAIL_DIR",nullptr,0);
    if (!n) return {};
    std::wstring value(n,L'\0');
    const auto m=GetEnvironmentVariableW(L"ORBIT_RAIL_DIR",value.data(),n);
    require(m<n,"Rail directory changed during lookup");
    value.resize(m);
    return value;
#else
    const auto* value=std::getenv("ORBIT_RAIL_DIR");
    return value?Path(value):Path{};
#endif
}

bool present(const Path& file) {
    std::error_code ec;
    const auto status=std::filesystem::symlink_status(file,ec);
    return !ec && std::filesystem::is_regular_file(status);
}

// The menu reads only a bounded header. World still verifies the complete
// descriptor, payload, finite states and SHA-256 when starting a flight.
void inspect_rail(SceneInfo& scene,const Path& path) {
    std::ifstream in(path,std::ios::binary);
    char magic[8]{};
    std::uint32_t length{};
    require(in.read(magic,8) && in.read(reinterpret_cast<char*>(&length),4) &&
            the_orbit_game_rail::matches_magic(magic,true) && length && length<=4*1024*1024,
            "请选择 Hermite v2 格式的 .trk 星历。");
    std::string header(length,'\0');
    require(bool(in.read(header.data(),length)),"星历文件不完整。");
    const the_orbit_game_rail::Metadata meta(header);
    const auto& data=meta.json;
    const auto& units=data.at("units");
    const auto unit=text(units,"radius",units.at("position").string());
    require(data.at("frame").string()=="ECLIPJ2000" && data.at("observer").string()=="SSB" &&
            data.at("abcorr").string()=="NONE" && (unit=="m" || unit=="cm" || unit=="km") &&
            meta.start<=0. && meta.end>0.,
            "星历须为 ECLIPJ2000、SSB，长度单位 m、cm 或 km，且覆盖 T+0。");
    in.seekg(0,std::ios::end);
    const auto end=in.tellg();
    require(end>=std::streampos(0),"无法读取星历长度。");
    const auto bytes=static_cast<std::uintmax_t>(end);
    require(bytes>=12+length && meta.bodies && meta.frames<=(bytes-12-length)/48/meta.bodies &&
            bytes==12+length+48*meta.frames*meta.bodies,"星历文件长度与采样数不符。");
    const auto& bodies=data.at("bodies").array;
    auto check_primary=[&](const std::string& name){
        require(std::any_of(bodies.begin(),bodies.end(),[&](const Json& row){
            return row.at("body_id").string()==name && has(row,"mass_kg") &&
                row.at("mass_kg").numeric()>0 && has(row,"radius") && row.at("radius").numeric()>0;
        }),"所选星历缺少关卡所需的主星 "+name);
    };
    if (!scene.contact_pair) check_primary(scene.primary);
    for (const auto& region:scene.regions) check_primary(region.primary);
    scene.epoch=data.at("epoch").string();
    scene.coverage_s=meta.end;
}

SceneInfo describe(const Json& doc) {
    SceneInfo scene;
    scene.id=doc.at("id").string();
    scene.title=doc.at("title").string();
    scene.epoch=doc.at("epoch").string();
    scene.primary=doc.at("primary").string();
    scene.reference=text(doc,"reference",scene.primary);
    scene.states=doc.at("source").string()=="states";
    scene.count=scene.states?static_cast<int>(doc.at("ships").array.size()):integer(doc.at("count"),10000);
    require(scene.count>0 && scene.count<=10000,"Invalid flight level size");
    scene.fit_hulls=flag(doc,"fit_hulls");
    scene.allow_ship_selection=flag(doc,"allow_ship_selection",true);
    scene.allow_personal_ships=flag(doc,"allow_personal_ships");
    scene.hint=text(doc,"hint");
    scene.view=text(doc,"view","orbit");
    if (has(doc,"altitude_km")) scene.altitude_km=doc.at("altitude_km").numeric();
    if (has(doc,"transfer")) {
        const auto& t=doc.at("transfer");
        scene.transfer={t.at("target").string(),t.at("days").numeric(),t.at("altitude_km").numeric(),
                        flag(t,"capture"),flag(t,"optimize",true)};
        if (flag(t,"torch")) {
            scene.transfer.torch=true;
            scene.transfer.boost_days=t.at("boost_days").numeric();
            scene.transfer.brake_days=t.at("brake_days").numeric();
            require(scene.transfer.boost_days>0. && scene.transfer.brake_days>0. &&
                    scene.transfer.boost_days+scene.transfer.brake_days<=scene.transfer.days,
                    "Invalid continuous transfer duration");
        }
        require(scene.transfer.days>0. && scene.transfer.altitude_km>0. &&
                !scene.transfer.target.empty(),"Invalid transfer defaults");
    }
    if (has(doc,"rendezvous")) {
        const auto& r=doc.at("rendezvous");
        scene.rendezvous={r.at("max_gap_m").numeric(),r.at("max_speed_m_s").numeric()};
    }
    if (has(doc,"benchmark") && text(doc.at("benchmark"),"kind")=="fleet_burn") {
        const auto& bench=doc.at("benchmark");
        const auto& burn=bench.at("burn");
        scene.fleet={burn.at("at_s").numeric(),burn.at("duration_s").numeric(),burn.at("thrust_n").numeric(),
                     bench.at("stop_s").numeric()};
        const auto& f=scene.fleet;
        require(f.delay>=.05 && f.duration>0. && f.thrust>0. && f.delay+f.duration<=f.stop,"Invalid fleet burn");
    }
    if (has(doc,"contact_pair")) {
        require(scene.states && scene.count==2 && !scene.allow_ship_selection,"Expected two fixed contact members");
        scene.contact_pair=true;
        const auto& rig=doc.at("contact_pair");
        auto& c=scene.contact;
        c.policy={rig.at("restitution").numeric(),rig.at("friction").numeric(),rig.at("max_closing_m_s").numeric(),
                  rig.at("max_lateral_m_s").numeric(),rig.at("max_angle_rad").numeric()};
        c.separation=rig.at("separation_m_s").numeric();
        c.advance=rig.at("advance_s").numeric();
        c.step_limit=rig.at("step_limit_s").numeric();
        require(c.separation>0. && c.advance>0. && c.step_limit>0. && c.step_limit<=3600.,"Invalid pair settings");
    }
    scene.summary=doc.at("summary").string();
    if (has(doc,"goals")) for (const auto& goal:doc.at("goals").array)
        scene.goals.push_back(goal.string());
    if (has(doc,"regions")) for (const auto& region:doc.at("regions").array) {
        const auto name=region.at("primary").string();
        scene.regions.push_back({name,text(region,"label",name),integer(region.at("count"))});
    }
    if (has(doc,"duration_s")) scene.duration_s=doc.at("duration_s").numeric();
    scene.available=true;
    if (!scene.states || has(doc,"rail")) {
        scene.rail=doc.at("rail").string();
        scene.rail_sha256=doc.at("sha256").string();
        require(scene.rail.size()>4 && scene.rail.substr(scene.rail.size()-4)==".trk" &&
                scene.rail.find_first_of("/\\:")==std::string::npos && scene.rail.find('\0')==std::string::npos &&
                doc.at("axes").string()=="ECLIPJ2000" &&
                (scene.states || doc.at("source").string()=="rail"),"Invalid Rail level identity");
        scene.coverage_s=doc.at("coverage_s").numeric();
        require(scene.coverage_s>0.,"Invalid Rail coverage");
    }
    return scene;
}

// Expand the single 32-bit integer using the MT19937 init_by_array recurrence.
// std::mt19937 then performs the twist and tempering. Use explicit two-word
// draws and rejection sampling so different C++ libraries agree on placement.
struct LevelSeed {
    using result_type=std::uint32_t;
    std::uint32_t key;
    template<class It> void generate(It first,It last) const {
        constexpr std::size_t n=624;
        require(last-first==624,"Unexpected MT state size");
        first[0]=19650218u;
        auto mix=[&](size_t i,std::uint32_t k) {
            const auto prev=std::uint32_t(first[i-1]);
            return (prev^(prev>>30))*k;
        };
        for (size_t i=1;i<n;++i) first[i]=std::uint32_t(mix(i,1812433253u)+i);
        size_t i=1;
        auto increment=[&] { if (++i==n) { first[0]=first[n-1]; i=1; } };
        for (size_t j=0;j<n;++j) {
            first[i]=std::uint32_t((first[i]^mix(i,1664525u))+key);
            increment();
        }
        for (size_t j=1;j<n;++j) {
            first[i]=std::uint32_t((first[i]^mix(i,1566083941u))-i);
            increment();
        }
        first[0]=0x80000000u;
    }
};

struct Random {
    std::mt19937 engine;
    explicit Random(std::uint32_t seed) {
        LevelSeed sequence{seed};
        engine.seed(sequence);
    }
    double unit() {
        const auto a=engine()>>5;
        const auto b=engine()>>6;
        return (a*67108864.+b)/9007199254740992.;
    }
    double draw(const std::array<double,2>& range) {
        return range[0]+(range[1]-range[0])*unit();
    }
    void shuffle(std::vector<double>& values) {
        for (size_t n=values.size();n>1;--n) {
            int bits=0;
            for (size_t v=n;v;v>>=1) ++bits;
            size_t index;
            do { index=engine()>>(32-bits); } while(index>=n);
            std::swap(values[n-1],values[index]);
        }
    }
};


double dot(const Vec3& a,const Vec3& b) { return a[0]*b[0]+a[1]*b[1]+a[2]*b[2]; }
Vec3 cross(const Vec3& a,const Vec3& b) {
    return {a[1]*b[2]-a[2]*b[1],a[2]*b[0]-a[0]*b[2],a[0]*b[1]-a[1]*b[0]};
}
double length(const Vec3& v) { return std::hypot(v[0],v[1],v[2]); }
Vec3 unit(Vec3 v) {
    const auto n=length(v);
    require(n>1e-15 && std::isfinite(n),"Undefined attitude direction");
    for (auto& x:v) x/=n;
    return v;
}
Quaternion rotation(Vec3 axis,double angle) {
    const double s=std::sin(angle*.5);
    const auto v=unit(axis);
    return {v[0]*s,v[1]*s,v[2]*s,std::cos(angle*.5)};
}
Quaternion product(const Quaternion& a,const Quaternion& b) {
    const auto [x,y,z,w]=a;
    const auto [i,j,k,r]=b;
    Quaternion q{w*i+x*r+y*k-z*j,w*j-x*k+y*r+z*i,w*k+x*j-y*i+z*r,w*r-x*i-y*j-z*k};
    const double n=std::hypot(std::hypot(q[0],q[1]),std::hypot(q[2],q[3]));
    for (auto& value:q) value/=n;
    return q;
}
Vec3 rotate(const Quaternion& q,const Vec3& v) {
    const Vec3 axis{q[0],q[1],q[2]};
    const auto t=cross(axis,v),u=cross(axis,t);
    return {v[0]+2*(q[3]*t[0]+u[0]),v[1]+2*(q[3]*t[1]+u[1]),v[2]+2*(q[3]*t[2]+u[2])};
}
Quaternion pointing(Vec3 direction,Vec3 up) {
    const Vec3 nose{0,0,-1};
    const auto d=unit(direction),a=cross(nose,d);
    const auto angle=std::atan2(length(a),dot(nose,d));
    auto q=rotation(length(a)<1e-12 ? Vec3{0,1,0} : a,angle);
    const auto dorsal=rotate(q,{0,1,0});
    const double along=dot(d,up);
    for (int j=0;j<3;++j) up[j]-=d[j]*along;
    const auto desired=unit(up);
    const double roll=std::atan2(dot(d,cross(dorsal,desired)),dot(dorsal,desired));
    return product(rotation(d,roll),q);
}

struct Template {
    Ship info;
    BodySpec body;
    double docking_radius{};
};

// The legacy single drive consumes tanks in feed order. Build mass stages
// backwards so each baseline contains every tank still full downstream.
void compile_profile(const Json& doc,Template& t) {
    const auto& mass=doc.at("mass");
    const auto& drive=doc.at("systems").at("drive");
    const auto& tanks=mass.at("tanks");
    const auto& order=drive.at("feed_order");
    const bool single=mass.at("model").string()=="endpoints.v1";
    require((single || mass.at("model").string()=="tanks.v1") && order.kind=='a' &&
            !order.array.empty() && (!single || order.array.size()==1) &&
            order.array.size()==tanks.object.size(),"Invalid ship feed order");
    auto& ship=t.info;
    Vec3 center=vector_of<3>(mass.at("dry_com_m"));
    const auto diagonal=vector_of<3>(mass.at("dry_inertia_kg_m2"));
    Tensor inertia{diagonal[0],diagonal[1],diagonal[2],0.,0.,0.};
    std::set<std::string> seen;
    for (auto it=order.array.rbegin();it!=order.array.rend();++it) {
        require(seen.insert(it->string()).second,"Repeated tank ID");
        const auto& tank=tanks.at(it->string());
        const double load=tank.at("initial_kg").numeric();
        require(load>0. && load<=tank.at("capacity_kg").numeric(),"Invalid tank load");
        auto position=single?vector_of<3>(mass.at("initial_com_m")):vector_of<3>(tank.at("center_m"));
        const auto specific=vector_of<3>(tank.at("inertia_per_kg_m2"));
        if (single)
            for (int j=0;j<3;++j) position[j]+=ship.dry_kg/load*(position[j]-center[j]);
        const double base=ship.dry_kg+ship.fuel_kg;
        t.body.mass_stages.push_back({base+load,base,center,position,inertia,specific});
        Vec3 arm;
        const double ratio=load/(base+load);
        for (int j=0;j<3;++j) {
            arm[j]=position[j]-center[j];
            center[j]+=ratio*arm[j];
        }
        const auto [x,y,z]=arm;
        const Tensor shift{y*y+z*z,x*x+z*z,x*x+y*y,-x*y,-x*z,-y*z};
        ship.tanks.push_back({it->string(),base,base+load,inertia[0],specific[0],shift[0]});
        for (int j=0;j<6;++j) inertia[j]+=base*ratio*shift[j]+(j<3?load*specific[j]:0.);
        ship.fuel_kg+=load;
    }
    t.body.enable_profile_rotation();
}

// Only a verified local directory name can select a shipyard export. The
// game uses the same v2 mass profile reader for personal and built-in ships.
bool personal_id(const std::string& id) {
    return id.size()>0 && id.size()<=64 && id.find_first_not_of(
        "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-")==std::string::npos;
}
Path personal_dir(const Path& assets) {
#ifdef _WIN32
    const auto value=::_wgetenv(L"ORBIT_SHIP_DIR");
#else
    const auto value=std::getenv("ORBIT_SHIP_DIR");
#endif
    if (value && *value) {
        Path dir(value);
        if (dir.is_absolute()) return dir;
    }
    return assets.parent_path().parent_path().parent_path()/"ships";
}

Template ship_template(const Path& assets,const std::string& id) {
    const bool external=id.rfind("personal:",0)==0;
    const auto key=external?id.substr(9):id;
    require(personal_id(key),"Invalid ship ID");
    const auto dir=external?personal_dir(assets):assets/"ships";
    require(!std::filesystem::is_symlink(dir) && !std::filesystem::is_symlink(dir/key),
            "Ship resources cannot use symlinks");
    auto doc=read_object(dir/key/"ship.json");
    if (external) {
        const auto mesh=dir/key/"model.glb";
        require(doc.at("visual").at("model_path").string()=="model.glb" &&
                present(mesh) && std::filesystem::file_size(mesh)<=16*1024*1024,
                "Expected the bundled shipyard mesh");
        std::ifstream file(mesh,std::ios::binary);
        char magic[4]{};
        require(file.read(magic,4) && std::string(magic,4)=="glTF","Invalid GLB header");
    }
    Template t;
    auto& ship=t.info;
    ship.id=id;
    require(doc.at("schema").string()=="the_orbit_game.ship-type.v2" &&
            doc.at("id").string()==key,"Ship template identity mismatch");
    ship.name=doc.at("name").string();
    const auto& visual=doc.at("visual");
    ship.model=external?id:text(visual,"asset_id",id);
    require((external || personal_id(ship.model)) && visual.at("model_path").string()=="model.glb",
            "Invalid ship model");
    ship.selectable=external || flag(doc,"selectable",true);
    require(!ship.name.empty() && ship.name.size()<=256,"Invalid ship name");
    const auto& shape=doc.at("hull").at("collision");
    require(shape.at("kind").string()=="sphere.v1","Only sphere collision shapes are supported");
    ship.radius_m=shape.at("radius_m").numeric();
    t.body.shape_center_m=vector_of<3>(shape.at("center_m"));
    const auto& mass=doc.at("mass");
    ship.dry_kg=mass.at("dry_mass_kg").numeric();
    const auto& systems=doc.at("systems");
    if (has(systems,"drive")) {
        const auto& drive=systems.at("drive");
        ship.isp_s=drive.at("isp_s").numeric();
        ship.thrust_n=drive.at("thrust_n").numeric();
        require(ship.isp_s>0. && ship.thrust_n>0.,"Invalid main drive");
    }
    if (has(systems,"control")) {
        const auto& control=systems.at("control");
        require(control.at("kind").string()=="torque.v1","Unsupported attitude system");
        ship.max_rate_deg_s=vector_of<3>(control.at("max_rate_deg_s"));
        ship.max_torque_nm=vector_of<3>(control.at("max_torque_nm"));
        ship.delay_s=has(control,"delay_s") ? control.at("delay_s").numeric() : 0.;
        for (int axis=0;axis<3;++axis)
            require((ship.max_torque_nm[axis]>0. || (!external && ship.max_torque_nm[axis]==0.)) &&
                    ship.max_rate_deg_s[axis]>0.,"Invalid attitude rating");
        require(ship.delay_s>=0.,"Invalid attitude delay");
        ship.spin_rate_deg_s=std::min(ship.max_rate_deg_s[0],ship.max_rate_deg_s[1]);
    }
    if (mass.at("model").string()=="fixed_inertia.v1") {
        ship.fuel_kg=mass.at("fuel_mass_kg").numeric();
        t.body.inertia_kg_m2=vector_of<6>(mass.at("inertia_kg_m2"));
        ship.fixed_pitch_inertia=t.body.inertia_kg_m2->at(0);
    } else compile_profile(doc,t);
    if (has(doc,"port")) {
        const auto& port=doc.at("port");
        ship.port_id=port.at("id").string();
        ship.port_position_m=vector_of<3>(port.at("position_m"));
        ship.port_radius_m=port.at("radius_m").numeric();
        t.docking_radius=has(port,"docking_radius_m")?port.at("docking_radius_m").numeric():ship.radius_m;
        require(t.docking_radius>0 && ship.port_radius_m>0,"Invalid ship interface");
    }
    require(ship.dry_kg>0 && ship.fuel_kg>=0 && ship.radius_m>0 &&
            (!ship.selectable || (ship.isp_s>0 && ship.thrust_n>0 && ship.spin_rate_deg_s>0)),"Invalid ship template");
    t.body.inertial_mass_kg=ship.dry_kg+ship.fuel_kg;
    t.body.radius_m=ship.radius_m;
    return t;
}

std::string body_id(const Json& doc,int i) {
    return doc.at("prefix").string()+(i<10?"0":"")+std::to_string(i);
}

void place(Deployment& d, const Template& t, std::string id, const std::string& name,
           const std::string& primary, const Row& row, Quaternion orientation, bool paired) {
    auto info=t.info;
    auto body=t.body;
    body.id=id;
    if (paired && !info.port_id.empty()) info.radius_m=body.radius_m=t.docking_radius;
    else info.port_id.clear();
    std::copy_n(row.begin(),3,body.position_m.begin());
    std::copy_n(row.begin()+3,3,body.velocity_m_s.begin());
    body.orientation_xyzw=orientation;
    d.names.emplace(id,name);
    d.primaries.emplace(id,primary);
    d.ships.emplace(id,std::move(info));
    d.bodies.push_back(std::move(body));
}


struct Primary {
    double radius,mu;
    Row offset;
};

std::map<std::string,Primary> background(Deployment& d) {
    // The same public engine that will run the scenario verifies the entire
    // file and pin. Only its SI state and physical metadata enter deployment.
    World background(d.spec);
    const auto state=background.state();
    const auto bodies=background.specification();
    const auto ref=std::find(state.ids.begin(),state.ids.end(),d.scene.primary);
    require(ref!=state.ids.end() && bodies.size()==state.rows.size(),"Deployment primary unavailable");
    const auto& row=state.rows.at(static_cast<size_t>(ref-state.ids.begin()));
    d.spec.origin=Origin{0.,{row[0],row[1],row[2]},{row[3],row[4],row[5]}};
    std::map<std::string,Primary> result;
    for (size_t i=0;i<bodies.size();++i) {
        Row delta;
        for (int j=0;j<6;++j) delta[j]=state.rows[i][j]-row[j];
        const auto& b=bodies[i];
        result.emplace(b.id,Primary{b.radius_m,b.gravity_mass_kg*G,delta});
    }
    return result;
}

void explicit_states(Deployment& d,const Json& doc,const std::string& pilot,const std::string& default_ship,
                     const std::map<std::string,Template>& ships) {
    d.pilot=doc.at("pilot").string();
    d.target=text(doc,"target");
    d.focus=text(doc,"focus",d.pilot);
    if (d.spec.mode==Mode::Rail && !d.scene.contact_pair) {
        // The selected ephemeris provides the central body at the local origin.
        background(d);
    } else if (has(doc,"gravity_bodies")) {
        for (const auto& entry:doc.at("gravity_bodies").array) {
            BodySpec body;
            body.id=entry.at("id").string();
            body.gravity_mass_kg=body.inertial_mass_kg=entry.at("mu_m3_s2").numeric()/G;
            body.radius_m=entry.at("radius_m").numeric();
            if (has(entry,"position_m")) body.position_m=vector_of<3>(entry.at("position_m"));
            if (has(entry,"velocity_m_s")) body.velocity_m_s=vector_of<3>(entry.at("velocity_m_s"));
            d.names[body.id]=text(entry,"name",body.id);
            d.bodies.push_back(std::move(body));
        }
    }
    for (const auto& entry:doc.at("ships").array) {
        const auto& id=entry.at("id").string();
        auto kind=text(entry,"ship_type",text(doc,"ship_type",default_ship));
        if (has(doc,"ship_types")) kind=text(doc.at("ship_types"),id,kind);
        if (id==d.pilot && !pilot.empty()) kind=pilot;
        auto t=ships.at(kind);
        if (has(entry,"port_position_m") && !t.info.port_id.empty())
            t.info.port_position_m=vector_of<3>(entry.at("port_position_m"));
        const auto p=vector_of<3>(entry.at("position_m"));
        const auto v=vector_of<3>(entry.at("velocity_m_s"));
        auto q=vector_of<4>(entry.at("orientation_xyzw"));
        require(!d.ships.count(id),"Duplicate ship ID");
        // Explicit states already specify the separation; keep the model's hull.
        t.docking_radius=t.info.radius_m;
        place(d,t,id,text(entry,"name",id),text(entry,"primary",d.scene.primary),
              {p[0],p[1],p[2],v[0],v[1],v[2]},q,true);
    }
    require(d.ships.count(d.pilot) && (d.target.empty() || d.ships.count(d.target)),"Invalid explicit roster");
    if (d.scene.contact_pair) {
        require(d.bodies.size()==2 && d.pilot!=d.target && d.ships.count(d.target),"Invalid contact members");
        auto member=[&](const BodySpec& body){
            const auto& s=d.ships.at(body.id);
            require(!s.port_id.empty() && s.port_id==d.ships.at(d.pilot).port_id,"Incompatible ports");
            return constraints::Member{body,{{"hull",{},body.radius_m,false},
                                             {"port",s.port_position_m,s.port_radius_m,true}}};
        };
        d.rig.emplace(member(d.bodies[0]),member(d.bodies[1]),d.scene.contact.policy);
        d.bodies=d.rig->bodies();
    }
}

void orbits(Deployment& d, const Json& doc, const std::string& pilot, const std::string& default_ship,
            const std::map<std::string,Template>& ships) {
    const auto primaries=background(d);
    d.pilot=text(doc,"pilot",body_id(doc,1));
    d.target=text(doc,"target",d.scene.count>1?body_id(doc,2):"");
    d.focus=text(doc,"focus",d.scene.primary);
    const auto seed=integer(doc.at("seed"),2147483647);
    Random rng(static_cast<std::uint32_t>(seed));
    const auto inclinations=vector_of<2>(doc.at("inclination_range_deg"));
    const bool multi=has(doc,"regions");
    // All reviewed paired deployments use the first two IDs in region one.
    const auto* pair=has(doc,"pair")?&doc.at("pair"):nullptr;
    double shortest_period=std::numeric_limits<double>::infinity();
    if (pair) require(vector_of<2>(pair->at("indices"))==std::array<double,2>{1.,2.},"Unsupported pair slots");
    auto region=[&](const Json& options) {
        const auto primary=options.at("primary").string();
        const auto& center=primaries.at(primary);
        const auto count=integer(options.at("count"),10000);
        const auto heights=vector_of<2>(options.at("altitude_range_km"));
        const int first=static_cast<int>(d.bodies.size())+1;
        const int paired=pair && first==1?2:0;
        require(count>=paired && count>0 && first+count-1<=d.scene.count &&
                center.mu>0 && center.radius>0 && heights[0]>0 && heights[1]>=heights[0],
                "Invalid orbital region");
        std::vector<double> shells;
        if (multi) {
            const int n=count-paired;
            for (int i=0;i<n;++i) shells.push_back(heights[0]+(heights[1]-heights[0])*i/std::max(1,n-1));
            rng.shuffle(shells);
        }
        for (int i=0;i<count;++i) {
            const auto id=body_id(doc,first+i);
            std::string name=id;
            double height,inc=0.,node=0.,phase=0.;
            if (i<paired) {
                height=pair->at("altitude_km").numeric();
                name=pair->at("names").array.at(i).string();
                phase=i*pair->at("separation_m").numeric()/(center.radius+1000*height);
            } else {
                if (multi) {
                    height=shells.back();
                    shells.pop_back();
                } else height=rng.draw(heights);
                inc=rng.draw(inclinations)*(pi/180.);
                node=rng.unit()*(2*pi);
                phase=rng.unit()*(2*pi);
            }
            const double radius=center.radius+1000*height;
            require(height>0 && std::isfinite(radius),"Invalid orbit altitude");
            const double speed=std::sqrt(center.mu/radius);
            shortest_period=std::min(shortest_period,2.*pi*radius/speed);
            const Vec3 u{std::cos(node),std::sin(node),0.};
            const Vec3 v{-std::sin(node)*std::cos(inc),std::cos(node)*std::cos(inc),std::sin(inc)};
            Row row;
            Vec3 radial,along;
            // The public engine takes absolute inertial rows for both members
            // of a pair; the former private differential particle is omitted.
            for (int j=0;j<3;++j) {
                radial[j]=u[j]*std::cos(phase)+v[j]*std::sin(phase);
                along[j]=v[j]*std::cos(phase)-u[j]*std::sin(phase);
                row[j]=radius*radial[j]+center.offset[j];
                row[3+j]=speed*along[j]+center.offset[3+j];
            }
            auto orientation=pointing(along,radial);
            if (i<paired) {
                orientation=pointing({0.,1.-2*i,0.},{1.,0.,0.});
                orientation=product(rotation({0.,0.,1.},pair->at("tilt_deg").numeric()*(pi/180.)),orientation);
            }
            auto kind=text(doc,"ship_type",default_ship);
            if (has(doc,"ship_types")) kind=text(doc.at("ship_types"),id,kind);
            if (!pilot.empty() && id==d.pilot) kind=pilot;
            place(d,ships.at(kind),id,name,primary,row,orientation,i<paired);
        }
    };
    if (multi) for (const auto& item:doc.at("regions").array) region(item);
    else region(doc);
    if (d.scene.count>=256) {
        unsigned threads=d.scene.rail_threads;
        if (const char* value=std::getenv("ORBIT_RAIL_THREADS"); value && *value) {
            const auto end=value+std::char_traits<char>::length(value);
            const auto parsed=std::from_chars(value,end,threads);
            require(parsed.ec==std::errc{} && parsed.ptr==end && threads>=1 && threads<=64,
                    "ORBIT_RAIL_THREADS must be an integer from 1 to 64");
        } else if (!threads) {
            // Bound synchronization overhead on modest fleets. Include the
            // owner in the count and leave capacity for the Viewer and Jolt.
            const unsigned use=std::min(6u,(static_cast<unsigned>(d.scene.count)+255)/256);
            threads=std::min(use,std::max(1u,std::thread::hardware_concurrency()/2));
        }
        d.spec.gravity_threads=std::min(threads,static_cast<unsigned>(d.scene.count)/64);
        // Use the fastest initial orbit only to bound work between commits.
        // Deep-space fleets retain long windows. IAS15 still chooses every
        // internal step and the engine still splits at all scheduled inputs.
        constexpr double fleet_orbits_per_window=700.;
        const double span=std::floor(shortest_period*fleet_orbits_per_window/d.scene.count);
        d.spec.window_s=std::clamp(span,30.,21600.);
    }
    require(d.bodies.size()==size_t(d.scene.count) && d.ships.count(d.pilot) &&
            (d.target.empty() || d.ships.count(d.target)) &&
            (d.ships.count(d.focus) || primaries.count(d.focus)),"Invalid flight roster");
}
} // namespace

Scenes::Scenes(Path assets):assets_(std::move(assets)) {
    const auto directory=assets_/"levels";
    require(!std::filesystem::is_symlink(directory),"Level directory cannot use symlinks");
    const auto ships=read_object(assets_/"ships"/"index.json");
    require(ships.at("schema").string()=="orbit_game.ships.v1","Invalid ship catalog");
    for (const auto& item:ships.at("types").array) {
        const auto& id=item.string();
        require(personal_id(id) && !contains(types_,id),"Invalid or duplicate ship type");
        types_.push_back(id);
    }
    default_ship_=ships.at("default").string();
    require(contains(types_,default_ship_),"Default ship missing from catalog");
    const auto index=read_object(directory/"index.json");
    require(index.at("schema").string()=="the_orbit_game.flight-levels.v1" &&
            index.at("scenes").kind=='a',"Unsupported scene catalog");
    central_body_=text(index,"central_body");
    if (has(index,"parents"))
        for (const auto& [id,parent]:index.at("parents").object) parents_.emplace(id,parent.string());
    for (const auto& entry:index.at("scenes").array) {
        const auto& file=entry.string();
        require(file.size()>5 && file.substr(file.size()-5)==".json","Invalid level filename");
        const auto id=file.substr(0,file.size()-5);
        require(id.find_first_not_of("abcdefghijklmnopqrstuvwxyz0123456789-")==std::string::npos &&
                !contains(ids_,id),"Invalid or duplicate level ID");
        ids_.push_back(id);
    }
    for (const auto& id:ids_) {
        SceneInfo info;
        try { info=describe(level_doc(directory,ids_,id)); }
        catch (const std::exception&) { continue; } // list() reports malformed levels individually.
        if (!info.rail.empty()) {
            const auto pin=pins_.emplace(info.rail,info.rail_sha256);
            require(pin.first->second==info.rail_sha256,"Conflicting Rail hashes in level catalog");
        }
    }
}

void Scenes::configure(SceneInfo& scene,WorldSpec& spec,const FlightSettings& settings) const {
    const auto directory=assets_/"levels";
    const auto it=settings.levels.find(scene.id);
    const LevelSettings defaults;
    const auto& selected=it==settings.levels.end()?defaults:it->second;
    require(!scene.contact_pair || !selected.orbit_only,"双船对接练习需要检测碰撞。");
    scene.orbit_only=selected.orbit_only;
    scene.rail_threads=selected.rail_threads;
    scene.default_rail=scene.rail;
    scene.default_coverage_s=scene.coverage_s;
    if (selected.duration_s!=0.) scene.duration_s=selected.duration_s;
    const bool custom=!selected.file.empty();
    if (custom || !scene.rail.empty()) {
        spec.mode=Mode::Rail;
        if (custom) {
            require(selected.file.is_absolute() && selected.file.extension()==".trk","请选择 .trk 星历文件的绝对路径。");
            spec.rail_path=selected.file;
            scene.rail=selected.file.filename().u8string();
            spec.rail_sha256=selected.sha256;
            // Standard filenames keep the published digest across levels.
            if (pins_.count(scene.rail)) {
                require(selected.sha256.empty() || selected.sha256==pins_.at(scene.rail),
                        "所选星历与同名标准文件的 SHA-256 不符。自制星历请使用独立文件名并重新选择。");
                spec.rail_sha256=pins_.at(scene.rail);
            }
        } else {
            const auto name=std::filesystem::u8path(scene.rail);
            spec.rail_path=directory/name;
            spec.rail_sha256=scene.rail_sha256;
            if (!present(spec.rail_path)) {
                const auto fallback=settings.directory.empty()?external_rails():settings.directory;
                if (!fallback.empty()) spec.rail_path=fallback/name;
            }
        }
        if (!present(spec.rail_path)) {
            scene.available=false;
            scene.reason="缺少 "+scene.rail+"，请打开「星历与时长」选择文件或目录。";
            return;
        }
        require(spec.rail_sha256.size()==64 && spec.rail_sha256.find_first_not_of("0123456789abcdef")==std::string::npos,
                "请重新选择星历以记录 SHA-256。");
        if (custom) inspect_rail(scene,spec.rail_path);
    }
    require(std::isfinite(scene.duration_s) && scene.duration_s>=0. &&
            (!scene.coverage_s || scene.duration_s<=scene.coverage_s),"模拟时长超出星历覆盖范围。");
}

std::vector<SceneInfo> Scenes::list(const FlightSettings& settings) const {
    const auto directory=assets_/"levels";
    std::vector<SceneInfo> result;
    for (const auto& id:ids_) {
        try {
            auto doc=level_doc(directory,ids_,id);
            auto info=describe(doc);
            const auto pilot=info.states?doc.at("pilot").string():text(doc,"pilot",body_id(doc,1));
            info.pilot_ship=text(doc,"ship_type",default_ship_);
            if (info.states) for (const auto& ship:doc.at("ships").array)
                if (ship.at("id").string()==pilot) info.pilot_ship=text(ship,"ship_type",info.pilot_ship);
            if (has(doc,"ship_types")) info.pilot_ship=text(doc.at("ship_types"),pilot,info.pilot_ship);
            require(contains(types_,info.pilot_ship),"Unknown pilot ship type in level");
            WorldSpec spec;
            try { configure(info,spec,settings); }
            catch (const std::invalid_argument& error) { info.available=false; info.reason=error.what(); }
            // Match the seeded altitude draws used by orbits() without
            // opening any large ephemeris just to display the menu.
            if (!info.states && info.regions.empty()) {
                Random random(static_cast<std::uint32_t>(integer(doc.at("seed"),2147483647)));
                const auto range=vector_of<2>(doc.at("altitude_range_km"));
                for (int i=0;i<info.count;++i) {
                    if (i<2 && has(doc,"pair")) {
                        info.altitudes_km.push_back(doc.at("pair").at("altitude_km").numeric());
                    } else {
                        info.altitudes_km.push_back(random.draw(range));
                        random.unit();
                        random.unit();
                        random.unit();
                    }
                }
            }
            result.push_back(std::move(info));
        } catch (const std::exception& error) {
            SceneInfo missing;
            missing.id=missing.title=id;
            missing.reason=error.what();
            result.push_back(std::move(missing));
        }
    }
    return result;
}

std::vector<Ship> Scenes::ships() const {
    std::vector<Ship> result;
    for (const auto& id:types_) {
        auto info=ship_template(assets_,id).info;
        if (info.selectable) result.push_back(std::move(info));
    }
    std::error_code ec;
    const auto dir=personal_dir(assets_);
    if (std::filesystem::is_symlink(dir,ec)) return result;
    std::set<std::string> keys;
    for (std::filesystem::directory_iterator it(dir,ec),end; !ec && it!=end && keys.size()<128; it.increment(ec)) {
        const auto name=it->path().filename().u8string();
        std::error_code status_error;
        if (personal_id(name) && std::filesystem::is_directory(it->symlink_status(status_error)) && !status_error)
            keys.insert("personal:"+name);
    }
    for (const auto& id:keys) {
        try { result.push_back(ship_template(assets_,id).info); }
        catch (const std::exception&) { /* A malformed optional ship must not block other scenes. */ }
    }
    return result;
}

Deployment Scenes::deploy(const std::string& level,const std::string& pilot_ship,const FlightSettings& settings) const {
    const bool external=pilot_ship.rfind("personal:",0)==0;
    const auto directory=assets_/"levels";
    const auto doc=level_doc(directory,ids_,level);
    Deployment d;
    d.scene=describe(doc);
    configure(d.scene,d.spec,settings);
    require(d.scene.available,d.scene.reason);
    std::map<std::string,Template> ships;
    for (const auto& id:types_) ships.emplace(id,ship_template(assets_,id));
    if (!pilot_ship.empty()) {
        require(d.scene.allow_ship_selection && (!external || d.scene.allow_personal_ships),"Ship selection disabled");
        if (external) ships.emplace(pilot_ship,ship_template(assets_,pilot_ship));
        require(ships.at(pilot_ship).info.selectable,"Ship cannot be selected");
    }
    if (d.spec.mode==Mode::Rail && d.scene.coverage_s>86400.) d.spec.window_s=21600.;
    if (d.scene.states) explicit_states(d,doc,pilot_ship,default_ship_,ships);
    else orbits(d,doc,pilot_ship,default_ship_,ships);
    d.scene.pilot_ship=d.ships.at(d.pilot).id;
    if (d.spec.mode==Mode::Rail) {
        d.primaries.insert(parents_.begin(),parents_.end());
        d.primaries.emplace(central_body_,"");
        d.central_body=central_body_;
    }
    return d;
}
} // namespace orbit_game
