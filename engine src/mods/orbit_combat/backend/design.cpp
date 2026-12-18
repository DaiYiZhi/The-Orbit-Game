#include "battle.hpp"
#include <numeric>

namespace combat {
namespace {
using Keys=std::initializer_list<const char*>;
void fields(const Json& j,Keys allowed) {
    check(j.kind=='o',"船型字段应为对象");
    for (const auto& [key,_]:j.object)
        if (std::find(allowed.begin(),allowed.end(),key)==allowed.end())
            throw Refusal("未知船型字段 "+key.substr(0,64));
}
const Json& field(const Json& j,const char* key) {
    if (!has(j,key)) throw Refusal(string("缺少船型字段 ")+key);
    return j.at(key);
}
double number(const Json& j,const string& key,double low,double high) {
    const auto& v=field(j,key.c_str());
    if (v.kind!='d' || !(v.number>=low && v.number<=high))
        throw Refusal(key+" 需要 "+num(low)+" 到 "+num(high)+" 之间的数值");
    return v.number;
}
string identifier(const string& id) {
    check(!id.empty() && id.size()<=64 && id.front()>='a' && id.front()<='z' &&
          id.find_first_not_of("abcdefghijklmnopqrstuvwxyz0123456789_-.")==string::npos,
          "标识应由小写字母开头，仅包含小写字母、数字、点、横线或下划线");
    return id;
}
Vec3 axis(const Json& j) {
    Vec3 v=vector3(field(j,"axis"),1.);
    check(std::abs(length(v)-1.)<1.e-4,"炮塔 axis 必须是单位向量");
    return unit(v);
}
void parts(Loadout& d,const Json& j) {
    check(j.kind=='o' && j.object.size()<=96,"部件数量超限");
    for (const auto& [key,value]:j.object) {
        fields(value,{"hp"});
        check(key!="hull","船体 HP 请填写 hull.hp");
        d.parts[identifier(key)]=number(value,"hp",.01,1.e8);
    }
}

Loadout decode(const Json& j,bool child) {
    check(field(j,"schema").string()=="orbit_combat.ship.v1","无法识别船型版本");
    const auto& role=field(j,"role").string();
    check(role=="ship" || role=="missile" || role=="drone","未知船型用途");
    Loadout d;
    d.missile=role=="missile";
    d.drone=role=="drone";
    check(!child || d.missile || d.drone,"弹舱只接受导弹或无人机");
    check(!d.drone || !has(j,"bay"),"无人机不能嵌套弹舱");
    if (d.missile)
        fields(j,{"schema","id","name","role","hull","drive","parts","warhead","extensions"});
    else fields(j,{"schema","id","name","role","hull","drive","parts","guns","lasers","defense","bay","extensions"});
    d.id=identifier(field(j,"id").string());
    d.name=field(j,"name").string();
    check(!d.name.empty() && d.name.size()<=256 && std::none_of(d.name.begin(),d.name.end(),
          [](unsigned char x){return x<32;}),"请填写有效的船名");
    const auto& hull=field(j,"hull");
    fields(hull,{"hp","width_m","height_m","length_m","radius_m","laser_threshold_hp_s"});
    d.hp=number(hull,"hp",.01,1.e8);
    d.laser_threshold=number(hull,"laser_threshold_hp_s",0.,1.e8);
    d.size={number(hull,"width_m",.02,500.),number(hull,"height_m",.02,500.),number(hull,"length_m",.02,500.)};
    d.radius=number(hull,"radius_m",.01,500.);
    const auto& drive=field(j,"drive");
    if (d.missile) fields(drive,{"dry_kg","fuel_kg","thrust_n","isp_s"});
    else fields(drive,{"dry_kg","fuel_kg","thrust_n","isp_s","turn_deg_s","turn_accel_deg_s2"});
    d.dry=number(drive,"dry_kg",.1,1.e10);
    d.fuel=number(drive,"fuel_kg",0.,1.e10);
    d.isp=number(drive,"isp_s",1.,1.e6);
    d.thrust=number(drive,"thrust_n",0.,1.e11);
    parts(d,field(j,"parts"));
    if (has(j,"extensions")) {
        check(j.at("extensions").kind=='o');
        d.extensions=stringify(j.at("extensions"));
        check(d.extensions.size()<=8192,"扩展元数据不能超过 8 KiB");
    }
    if (d.missile) {
        check(!d.parts.empty(),"导弹需要至少一个可损伤部件");
        const auto& w=field(j,"warhead");
        fields(w,{"damage_hp","proximity_m","intercept_proximity_m","fragment_count","fragment_damage_hp",
                  "fragment_speed_m_s","fragment_range_m"});
        d.damage=number(w,"damage_hp",0.,1.e8);
        auto& payload=d.warhead;
        if (has(w,"proximity_m") || w.object.size()>1) {
            payload.proximity=number(w,"proximity_m",0.,1.e6);
            payload.intercept_proximity=has(w,"intercept_proximity_m")?
                number(w,"intercept_proximity_m",0.,1.e6):payload.proximity;
            payload.fragments=integer(field(w,"fragment_count"),0,10000000);
            payload.fragment_damage=number(w,"fragment_damage_hp",0.,1.e8);
            payload.fragment_speed=number(w,"fragment_speed_m_s",0.,1.e6);
            payload.range=number(w,"fragment_range_m",0.,1.e7);
            if (payload.proximity>0. || payload.intercept_proximity>0.)
                check(payload.fragments>0 && payload.fragment_speed>0. &&
                      payload.range>=std::max(payload.proximity,payload.intercept_proximity),
                      "近炸需要破片和正的扩张速度，球壳半径上限须覆盖引信距离");
        }
        return d;
    }
    d.turn=rad*number(drive,"turn_deg_s",.01,180.);
    d.spin=rad*number(drive,"turn_accel_deg_s2",.01,180.);
    std::set<string> ids;
    for (const auto* key:{"guns","lasers"})
        check(field(j,key).kind=='a' && j.at(key).array.size()<=16,"每类武器最多 16 个挂点");
    for (const auto& g:j.at("guns").array) {
        fields(g,{"id","position_m","axis","arc_deg","slew_deg_s","burst","rounds","speed_m_s","reload_s",
                  "azimuth_mrad","elevation_mrad","speed_sigma_m_s","damage_hp"});
        Mount m;
        m.id=identifier(field(g,"id").string());
        check(ids.insert(m.id).second,"武器 ID 重复");
        m.position=vector3(field(g,"position_m"),500.);
        m.axis=axis(g);
        m.arc=rad*number(g,"arc_deg",0.,180.);
        m.slew=rad*number(g,"slew_deg_s",.01,720.);
        m.burst=integer(field(g,"burst"),1,10000000);
        m.rounds=integer(field(g,"rounds"),0,100000000);
        m.speed=number(g,"speed_m_s",10.,100000.);
        m.reload=number(g,"reload_s",tick,3600.);
        m.precision={number(g,"azimuth_mrad",0.,100.)*.001,number(g,"elevation_mrad",0.,100.)*.001,
                     number(g,"speed_sigma_m_s",0.,1000.)};
        check(m.precision.speed<m.speed,"初速标准差必须低于炮口速度");
        m.damage=number(g,"damage_hp",0.,1000000.);
        d.mounts.push_back(m);
    }
    for (const auto& l:j.at("lasers").array) {
        fields(l,{"id","power_hp_s","period_m","axis","arc_deg"});
        const auto id=identifier(field(l,"id").string());
        check(ids.insert(id).second,"武器 ID 重复");
        d.lasers.push_back({id,number(l,"power_hp_s",0.,1.e7),number(l,"period_m",.01,1.e11),
                            axis(l),number(l,"arc_deg",0.,180.)*rad});
    }
    const auto& defense=field(j,"defense");
    fields(defense,{"power_hp_s","period_m"});
    d.pd=number(defense,"power_hp_s",0.,1.e7);
    d.pd_period=number(defense,"period_m",.01,1.e11);
    if (has(j,"bay")) {
        const auto& rack=j.at("bay");
        fields(rack,{"capacity","salvo_limit","reload_s","cargo"});
        d.capacity=integer(field(rack,"capacity"),0,10000);
        d.salvo=integer(field(rack,"salvo_limit"),1,64);
        d.reload=number(rack,"reload_s",tick,3600.);
        const auto& cargo=field(rack,"cargo");
        check(cargo.kind=='a' && cargo.array.size()<=16,"弹舱弹型最多 16 种");
        std::set<string> payloads;
        int remaining=d.capacity;
        for (const auto& entry:cargo.array) {
            fields(entry,{"count","eject_m_s","spacing_m","craft"});
            Cargo item;
            item.count=integer(field(entry,"count"),0,10000);
            remaining-=item.count;
            check(remaining>=0,"超过弹舱容量");
            item.eject=number(entry,"eject_m_s",1.,50000.);
            item.pitch=number(entry,"spacing_m",.05,2000.);
            item.craft=std::make_shared<Loadout>(decode(field(entry,"craft"),true));
            check(payloads.insert(item.craft->id).second,"弹舱型号 ID 重复");
            check(item.pitch>2.*item.craft->radius,"出舱间距应大于载荷碰撞直径");
            d.cargo.push_back(item);
        }
    }
    return d;
}
} // namespace

Loadout read_design(const Json& j) {return decode(j,false);}

Loadout from_designer(Loadout base,const Json& j) {
    const auto& hull=j.at("hull");
    const auto& dims=hull.at("dimensions_m");
    const auto& mass=j.at("mass");
    const auto& drive=j.at("systems").at("drive");
    base.name=j.at("name").string();
    base.id=identifier(j.at("id").string());
    base.size={dims.at("width").numeric(),dims.at("height").numeric(),dims.at("length").numeric()};
    base.radius=hull.at("collision").at("radius_m").numeric();
    check(mass.at("model").string()=="tanks.v1","导入需要设计器导出的 tanks.v1 船型");
    base.dry=mass.at("dry_mass_kg").numeric();
    base.fuel=0.;
    check(mass.at("tanks").kind=='o');
    for (const auto& tank:mass.at("tanks").object)
        base.fuel+=bounded(tank.second.at("initial_kg"),0.,bounded(tank.second.at("capacity_kg"),0.,1e10));
    base.isp=drive.at("isp_s").numeric();
    base.thrust=drive.at("thrust_n").numeric();
    if (has(j,"combat") && has(j.at("combat"),"parts")) {
        const auto& parts=j.at("combat").at("parts");
        base.parts.clear();
        for (const auto& [key,part]:parts.object) {
            auto hp=part.at("max_hp").numeric();
            if (key=="hull") {
                base.hp=hp;
                base.laser_threshold=bounded(part.at("threshold"),0.,1.e8);
            }
            else base.parts[identifier(key)]=hp;
        }
    }
    // A rotation joint in the designer describes visual articulation only.
    // Never infer a lethal firing sector from its rest pose or mesh name.
    base.lasers.clear();
    if (has(j,"extensions") && has(j.at("extensions"),"orbit.turret_lasers")) {
        const auto& lasers=j.at("extensions").at("orbit.turret_lasers");
        check(lasers.at("version").numeric()==1 && lasers.at("turrets").kind=='o');
        double distance=bounded(lasers.at("half_distance_m"),.01,1.e11);
        for (const auto& [key,m]:lasers.at("turrets").object) {
            check(key.rfind("part.",0)==0 && has(j.at("components"),key.substr(5)),"激光绑定了不存在的部件");
            double value=bounded(m.at("strength"),0.,1e7);
            if (boolean(m.at("enabled"))) base.lasers.push_back({identifier(key),value,distance*2.,bow,pi});
        }
    }
    return read_design(JsonParser(describe_loadout(base)).parse());
}

string describe_loadout(const Loadout& c) {
    string out="{\"schema\":\"orbit_combat.ship.v1\",\"role\":"+quote(c.missile?"missile":c.drone?"drone":"ship")+
        ",\"id\":"+quote(c.id)+",\"name\":"+quote(c.name)+",\"hull\":{\"hp\":"+num(c.hp)+
        ",\"width_m\":"+num(c.size[0])+",\"height_m\":"+num(c.size[1])+",\"length_m\":"+num(c.size[2])+
        ",\"laser_threshold_hp_s\":"+num(c.laser_threshold)+",\"radius_m\":"+num(c.radius)+"},\"drive\":{\"dry_kg\":"+num(c.dry)+
        ",\"fuel_kg\":"+num(c.fuel)+",\"isp_s\":"+num(c.isp)+",\"thrust_n\":"+num(c.thrust);
    if (!c.missile) out+=",\"turn_deg_s\":"+num(c.turn/rad)+",\"turn_accel_deg_s2\":"+num(c.spin/rad);
    out+="},\"parts\":{";
    for (const auto& [id,hp]:c.parts) {
        if (out.back()!='{') out+=',';
        out+=quote(id)+":{\"hp\":"+num(hp)+"}";
    }
    out+="},\"extensions\":"+c.extensions;
    if (c.missile) {
        const auto& w=c.warhead;
        return out+",\"warhead\":{\"damage_hp\":"+num(c.damage)+",\"proximity_m\":"+num(w.proximity)+
            ",\"intercept_proximity_m\":"+num(w.intercept_proximity)+",\"fragment_count\":"+num(w.fragments)+
            ",\"fragment_damage_hp\":"+num(w.fragment_damage)+",\"fragment_speed_m_s\":"+num(w.fragment_speed)+
            ",\"fragment_range_m\":"+num(w.range)+"}}";
    }
    out+=",\"guns\":"+list(c.mounts,[](const Mount& g){
        return "{\"id\":"+quote(g.id)+",\"position_m\":"+xyz(g.position)+",\"axis\":"+xyz(g.axis)+
            ",\"arc_deg\":"+num(g.arc/rad)+",\"slew_deg_s\":"+num(g.slew/rad)+
            ",\"burst\":"+num(g.burst)+",\"rounds\":"+num(g.rounds)+",\"speed_m_s\":"+num(g.speed)+
            ",\"reload_s\":"+num(g.reload)+",\"azimuth_mrad\":"+num(g.precision.az*1000.)+
            ",\"elevation_mrad\":"+num(g.precision.el*1000.)+",\"speed_sigma_m_s\":"+num(g.precision.speed)+
            ",\"damage_hp\":"+num(g.damage)+"}";
    });
    out+=",\"lasers\":"+list(c.lasers,[](const Laser& l){
        return "{\"id\":"+quote(l.id)+",\"axis\":"+xyz(l.axis)+",\"arc_deg\":"+num(l.arc/rad)+
            ",\"power_hp_s\":"+num(l.power)+",\"period_m\":"+num(l.period)+"}";
    });
    out+=",\"defense\":{\"power_hp_s\":"+num(c.pd)+",\"period_m\":"+num(c.pd_period)+"}";
    if (c.salvo>0) out+=",\"bay\":{\"capacity\":"+num(c.capacity)+",\"salvo_limit\":"+num(c.salvo)+
        ",\"reload_s\":"+num(c.reload)+",\"cargo\":"+list(c.cargo,[](const Cargo& item){
            return "{\"count\":"+num(item.count)+",\"eject_m_s\":"+num(item.eject)+
                ",\"spacing_m\":"+num(item.pitch)+",\"craft\":"+describe_loadout(*item.craft)+"}";
        })+"}";
    return out+"}";
}

string inspect_design(const Loadout& fit) {
    return "{\"design\":"+describe_loadout(fit)+",\"dv_m_s\":"+num(remaining_dv(fit.dry+fit.fuel,fit.dry,fit.isp))+
        ",\"accel_m_s2\":"+num(fit.thrust/(fit.dry+fit.fuel))+",\"wet_kg\":"+num(fit.dry+fit.fuel)+"}";
}

void Ship::equip(const Loadout& design) {
    fit=design;
    hp=fit.hp;
    health=fit.parts;
    guns.clear();
    for (const auto& mount:fit.mounts) {
        Turret t;
        t.pointing=mount.axis;
        t.rounds=mount.rounds;
        guns.push_back(t);
    }
}
int Ship::rounds() const {
    return std::accumulate(guns.begin(),guns.end(),0,[](int sum,const auto& g){return sum+g.rounds;});
}
Cargo* Ship::cargo(const string& type) {
    for (auto& item:fit.cargo) if (item.craft->id==type) return &item;
    return nullptr;
}
int Ship::stored(bool drones) const {
    int n=0;
    for (const auto& item:fit.cargo) if (item.craft->drone==drones) n+=item.count;
    return n;
}
bool Ship::damage(double amount,const string& part) {
    if (!alive() || amount<=0.) return false;
    auto it=health.find(part);
    double& value=it==health.end()?hp:it->second;
    value=std::max(0.,value-amount);
    if (fit.missile && value==0.) hp=0.;
    return !alive();
}
BodySpec Ship::body(const Row& motion,Vec3 forward,double mass) const {
    BodySpec b=particle(id,motion,mass);
    b.radius_m=fit.radius;
    b.orientation_xyzw=align(bow,forward);
    const auto [x,y,z]=fit.size;
    const double k=mass/12.;
    b.inertia_kg_m2=orbit::Tensor{k*(y*y+z*z),k*(x*x+z*z),k*(x*x+y*y),0.,0.,0.};
    return b;
}
} // namespace combat
