#include "scenes.hpp"
#include "rail_metadata.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <cstdlib>
#include <fstream>
#include <random>
#include <set>
#include <stdexcept>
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
const std::vector<std::string> levels{
    "solar","tutorial","jupiter","neptune","ferry","journey","expedition","jovian","stress","stress-burn"
};
const std::vector<std::string> templates{"flight","ferry","ferry-twin"};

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

Json level_doc(const Path& directory,const std::string& id,std::set<std::string> chain={}) {
    // Only known catalog names can reach the filesystem. Inheritance replaces
    // one top-level field at a time, including explicit null for a removed pair.
    require(contains(levels,id) && chain.insert(id).second,"Unknown or cyclic scenario");
    auto doc=read_object(directory/(id+".json"));
    require(doc.at("id").string()==id,"Level ID and filename disagree");
    if (has(doc,"extends")) {
        const auto& base=doc.at("extends").string();
        require(base.size()>5 && base.substr(base.size()-5)==".json","Invalid base level");
        auto parent=level_doc(directory,base.substr(0,base.size()-5),std::move(chain));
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

Path rail_path(const Path& directory,const Json& doc) {
    const auto name=doc.at("rail").string();
    const auto id=doc.at("id").string();
    const std::string expected=id=="journey"?"journey-730-20260521.trk":
        id=="expedition"?"expedition-2026-05-22.trk":id=="jovian"?"jovian-2030.trk":"flight-day1.trk";
    require(name==expected,"Unexpected Rail name for this scenario");
    const auto local=directory/name;
    if (name=="flight-day1.trk" || present(local)) return local;
    const auto other=external_rails();
    return other.empty()?local:other/name;
}

SceneInfo describe(const Path& directory,const Json& doc) {
    SceneInfo scene;
    scene.id=doc.at("id").string();
    scene.title=doc.at("title").string();
    scene.epoch=doc.at("epoch").string();
    scene.primary=text(doc,"primary","moon");
    scene.count=integer(doc.at("count"),10000);
    require(scene.count>0,"Empty flight level");
    scene.summary=doc.at("summary").string();
    if (has(doc,"goals")) for (const auto& goal:doc.at("goals").array)
        scene.goals.push_back(goal.string());
    if (has(doc,"regions")) for (const auto& region:doc.at("regions").array) {
        const auto name=region.at("primary").string();
        scene.regions.push_back({name,text(region,"label",name),integer(region.at("count"))});
    }
    if (scene.id=="tutorial") scene.summary="月轨双船，练习手动机动、近距交会与相对速度匹配。";
    if (scene.id=="expedition") {
        scene.title="深空远航 · 行星转移";
        scene.summary="7,300 天 · 17 天体。搜索转移窗口并复核借力方案。";
    }
    if (scene.id=="journey") scene.summary="730 天 · 地球 420 km 停泊轨道。需提供已生成的地月与行星星历。";
    scene.available=scene.id=="tutorial";
    if (!scene.available) {
        scene.coverage_s=doc.at("coverage_s").numeric();
        const auto path=rail_path(directory,doc);
        scene.available=present(path);
        if (!scene.available) scene.reason="需要已验证的星历文件 "+path.filename().u8string();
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
    ship.dry_kg=mass.at("dry_mass_kg").numeric();
    ship.isp_s=drive.at("isp_s").numeric();
    ship.thrust_n=drive.at("thrust_n").numeric();
    const auto& control=doc.at("systems").at("control");
    require(control.at("kind").string()=="torque.v1","Unsupported attitude system");
    const auto rates=vector_of<3>(control.at("max_rate_deg_s"));
    ship.max_rate_deg_s=rates;
    ship.max_torque_nm=vector_of<3>(control.at("max_torque_nm"));
    ship.delay_s=has(control,"delay_s") ? control.at("delay_s").numeric() : 0.;
    for (int axis=0;axis<3;++axis)
        require(ship.max_torque_nm[axis]>0. && rates[axis]>0.,"Invalid attitude rating");
    require(ship.delay_s>=0.,"Invalid attitude delay");
    ship.spin_rate_deg_s=std::min(rates[0],rates[1]);
    const auto& shape=doc.at("hull").at("collision");
    require(shape.at("kind").string()=="sphere.v1","Only sphere collision shapes are supported");
    ship.radius_m=shape.at("radius_m").numeric();
    t.body.shape_center_m=vector_of<3>(shape.at("center_m"));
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
    require(external?personal_id(key):contains(templates,id),"Unknown ship template");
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
    ship.name=text(doc,"name","标准航天器");
    require(!ship.name.empty() && ship.name.size()<=256,"Invalid ship name");
    if (id=="flight") {
        ship.dry_kg=doc.at("dry_mass_kg").numeric();
        ship.fuel_kg=doc.at("fuel_mass_kg").numeric();
        ship.isp_s=doc.at("isp_s").numeric();
        ship.thrust_n=doc.at("thrust_n").numeric();
        ship.radius_m=doc.at("radius_m").numeric();
        ship.spin_rate_deg_s=doc.at("turn_deg_s").numeric();
        ship.max_rate_deg_s.fill(ship.spin_rate_deg_s);
        t.docking_radius=doc.at("docking_radius_m").numeric();
        const auto& port=doc.at("port");
        ship.port_id=port.at("id").string();
        ship.port_position_m=vector_of<3>(port.at("position_m"));
        ship.port_radius_m=port.at("radius_m").numeric();
        require(t.docking_radius>0 && ship.port_radius_m>0,"Invalid ship interface");
        // This template specifies a sphere and no inertia tensor. The scalar
        // mass law leaves the corresponding initial spherical inertia fixed.
        const double inertia=.4*(ship.dry_kg+ship.fuel_kg)*ship.radius_m*ship.radius_m;
        ship.fixed_pitch_inertia=inertia;
        t.body.inertia_kg_m2=Tensor{inertia,inertia,inertia,0.,0.,0.};
    } else {
        require(doc.at("schema").string()=="the_orbit_game.ship-type.v2" &&
                doc.at("id").string()==key,"Ship template identity mismatch");
        compile_profile(doc,t);
    }
    require(ship.dry_kg>0 && ship.fuel_kg>=0 && ship.isp_s>0 && ship.thrust_n>0 &&
            ship.radius_m>0 && ship.spin_rate_deg_s>0,"Invalid ship template");
    t.body.inertial_mass_kg=ship.dry_kg+ship.fuel_kg;
    t.body.radius_m=ship.radius_m;
    return t;
}

std::string body_id(int i) {
    return std::string(i<10?"SC-0":"SC-")+std::to_string(i);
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


void practice(Deployment& d,const Json& doc,const Template& pilot,const Template& other) {
    // The legacy tutorial was an illustration. Give its port-frame initial
    // offsets and closing velocity to an actual two-craft lunar orbit.
    const auto& exercise=doc.at("practice");
    const auto center=vector_of<3>(exercise.at("center_m"));
    const auto velocity=vector_of<3>(exercise.at("velocity_m_s"));
    const auto tilt=vector_of<3>(exercise.at("angles_deg"));
    constexpr double arm=5.5, radius=3.4e6, mu=4.9028e12;
    const double speed=std::sqrt(mu/radius);
    const double theta=-exercise.at("node_s").numeric()*speed/radius;
    const Vec3 r{std::cos(theta),std::sin(theta)*std::cos(.31),std::sin(theta)*std::sin(.31)};
    const Vec3 v{-std::sin(theta),std::cos(theta)*std::cos(.31),std::cos(theta)*std::sin(.31)};
    const auto normal=cross(v,r);
    BodySpec moon;
    moon.id="moon";
    moon.gravity_mass_kg=moon.inertial_mass_kg=mu/G;
    moon.radius_m=1.7374e6;
    d.bodies.push_back(moon);
    d.names[moon.id]="月球";
    d.pilot=d.focus=body_id(1);
    d.target=body_id(2);
    Row own{},station{};
    // The tutorial's small hull and 5.5 m port arm differ from the ordinary
    // flight template. Keep centre separation positive with larger overrides.
    const double gap=std::max(center[2]+arm,pilot.info.radius_m+other.info.radius_m+.1);
    for (int j=0;j<3;++j) {
        station[j]=radius*r[j];
        station[3+j]=speed*v[j];
        own[j]=station[j]+center[0]*r[j]+center[1]*normal[j]+gap*v[j];
        own[3+j]=station[3+j]+velocity[0]*r[j]+velocity[1]*normal[j]+velocity[2]*v[j];
    }
    const auto pose=pointing({-v[0],-v[1],-v[2]},normal);
    const auto local=product(product(rotation({0,1,0},-tilt[0]*(pi/180.)),
                                     rotation({1,0,0},tilt[1]*(pi/180.))),
                             rotation({0,0,1},-tilt[2]*(pi/180.)));
    const auto& names=exercise.at("names").array;
    place(d,pilot,d.pilot,names.at(0).string(),moon.id,own,product(pose,local),false);
    place(d,other,d.target,names.at(1).string(),moon.id,station,pointing(v,normal),false);
    for (auto& entry:d.ships) if (entry.second.id=="flight") {
        entry.second.port_id=exercise.at("port_id").string();
        entry.second.port_position_m={0.,0.,-arm};
    }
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
        d.primaries[b.id]=b.id=="sun"?"":b.id=="moon"?"earth":
            (b.id=="io" || b.id=="europa" || b.id=="ganymede" || b.id=="callisto")?"jupiter":
            b.id=="titan"?"saturn":b.id=="charon"?"pluto":"sun";
    }
    return result;
}

void orbits(Deployment& d, const Json& doc, const std::string& pilot,
            const std::map<std::string,Template>& ships) {
    const auto primaries=background(d);
    d.pilot=text(doc,"pilot",body_id(1));
    d.target=text(doc,"target",d.scene.count>1?body_id(2):"");
    d.focus=text(doc,"focus",d.scene.primary);
    const auto seed=integer(doc.at("seed"),2147483647);
    Random rng(static_cast<std::uint32_t>(seed));
    const auto inclinations=vector_of<2>(doc.at("inclination_range_deg"));
    const bool multi=has(doc,"regions");
    // All reviewed paired deployments use the first two IDs in region one.
    const auto* pair=has(doc,"pair")?&doc.at("pair"):nullptr;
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
            const auto id=body_id(first+i);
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
            auto kind=text(doc,"ship_type","flight");
            if (has(doc,"ship_types")) kind=text(doc.at("ship_types"),id,kind);
            if (!pilot.empty() && id==d.pilot) kind=pilot;
            place(d,ships.at(kind),id,name,primary,row,orientation,i<paired);
        }
    };
    if (multi) for (const auto& item:doc.at("regions").array) region(item);
    else region(doc);
    require(d.bodies.size()==size_t(d.scene.count) && d.ships.count(d.pilot) &&
            (d.target.empty() || d.ships.count(d.target)) &&
            (d.ships.count(d.focus) || primaries.count(d.focus)),"Invalid flight roster");
}
} // namespace

Scenes::Scenes(Path assets):assets_(std::move(assets)) {
    require(!std::filesystem::is_symlink(assets_/"levels"),"Level directory cannot use symlinks");
}

std::vector<SceneInfo> Scenes::list() const {
    const auto directory=assets_/"levels";
    const auto index=read_object(directory/"index.json");
    require(index.at("schema").string()=="the_orbit_game.flight-levels.v1" &&
            index.at("scenes").kind=='a',"Unsupported scene catalog");
    std::vector<SceneInfo> result;
    std::set<std::string> seen;
    for (const auto& entry:index.at("scenes").array) {
        const auto& file=entry.string();
        if (file.size()<=5 || file.substr(file.size()-5)!=".json") continue;
        const auto id=file.substr(0,file.size()-5);
        if (!contains(levels,id)) continue;
        require(seen.insert(id).second,"Duplicate scenario in catalog");
        try {
            auto doc=level_doc(directory,id);
            auto info=describe(directory,doc);
            // Match the seeded altitude draws used by orbits() without
            // opening any large ephemeris just to display the menu.
            if (id!="tutorial" && info.regions.empty()) {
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
    for (const auto& id:templates) result.push_back(ship_template(assets_,id).info);
    std::error_code ec;
    const auto dir=personal_dir(assets_);
    if (std::filesystem::is_symlink(dir,ec)) return result;
    std::set<std::string> keys;
    for (std::filesystem::directory_iterator it(dir,ec),end; !ec && it!=end && keys.size()<128; it.increment(ec)) {
        const auto name=it->path().filename().u8string();
        if (personal_id(name) && it->is_directory(ec)) keys.insert("personal:"+name);
    }
    for (const auto& id:keys) {
        try { result.push_back(ship_template(assets_,id).info); }
        catch (const std::exception&) { /* A malformed optional ship must not block other scenes. */ }
    }
    return result;
}

Deployment Scenes::deploy(const std::string& level,const std::string& pilot_ship) const {
    const bool external=pilot_ship.rfind("personal:",0)==0;
    require(pilot_ship.empty() || contains(templates,pilot_ship) || (external && level=="ferry"),"Unknown pilot ship");
    const auto directory=assets_/"levels";
    const auto doc=level_doc(directory,level);
    Deployment d;
    d.scene=describe(directory,doc);
    require(d.scene.available,d.scene.reason);
    std::map<std::string,Template> ships;
    for (const auto& id:templates) ships.emplace(id,ship_template(assets_,id));
    if (external) ships.emplace(pilot_ship,ship_template(assets_,pilot_ship));
    if (level=="tutorial") {
        practice(d,doc,ships.at(pilot_ship.empty()?"flight":pilot_ship),ships.at("flight"));
        return d;
    }
    d.spec.mode=Mode::Rail;
    if (d.scene.coverage_s>86400. && d.scene.count==1) d.spec.window_s=3600.;
    d.spec.rail_path=rail_path(directory,doc);
    d.spec.rail_sha256=doc.at("sha256").string();
    require(d.spec.rail_sha256.size()==64 && doc.at("axes").string()=="ECLIPJ2000" &&
            doc.at("source").string()=="rail","Invalid Rail level identity");
    orbits(d,doc,pilot_ship,ships);
    if (level=="stress-burn") {
        const auto& bench=doc.at("benchmark");
        const auto& burn=bench.at("burn");
        require(bench.at("kind").string()=="fleet_burn" && d.ships.size()==1000,"Invalid fleet scenario");
        d.fleet={burn.at("at_s").numeric(),burn.at("duration_s").numeric(),burn.at("thrust_n").numeric(),
                 bench.at("stop_s").numeric()};
    }
    return d;
}
} // namespace orbit_game
