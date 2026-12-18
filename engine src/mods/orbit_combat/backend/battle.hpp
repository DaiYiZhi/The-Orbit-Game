#pragma once
#include "intercept.hpp"
#include "dispersion.hpp"
#include "shell.hpp"
#include "json.hpp"
#include <orbit/application.hpp>
#include <deque>
#include <map>
#include <set>

namespace combat {
using orbit::Host;
constexpr double tick=.25;
constexpr std::size_t packet_limit=384, missile_limit=192;
constexpr std::size_t automated_per_side=64;
constexpr Vec3 bow{0.,0.,-1.},starboard{1.,0.,0.};
struct Mount {
    string id;
    Vec3 position{},axis=bow;
    double arc=0.,slew=0.;
    int burst=0,rounds=0;
    double speed=0.,reload=0.,damage=0.;
    Precision precision;
};
struct Laser {
    string id;
    double power=0.,period=0.;
    Vec3 axis=bow;
    double arc=0.;
};
struct Loadout;
struct Warhead {
    double proximity=0.,intercept_proximity=0.,fragment_damage=0.,fragment_speed=0.,range=0.;
    int fragments=0;
};
struct Cargo {
    int count=0;
    double eject=0.,pitch=0.;
    std::shared_ptr<const Loadout> craft;
};
struct Loadout {
    string id,name,extensions="{}";
    bool missile=false,drone=false;
    Vec3 size{}; // width, height, length
    double radius=0.,hp=0.,dry=0.,fuel=0.,isp=0.,thrust=0.,turn=0.,spin=0.;
    std::map<string,double> parts;
    double damage=0.,pd=0.,pd_period=0.,laser_threshold=0.;
    Warhead warhead;
    int capacity=0,salvo=0;
    double reload=0.;
    std::vector<Cargo> cargo;
    std::vector<Mount> mounts;
    std::vector<Laser> lasers;
};
Loadout read_design(const Json& json);
Loadout from_designer(Loadout base,const Json& j);
string describe_loadout(const Loadout& c);
string inspect_design(const Loadout& fit);
struct Catalog {
    std::vector<Loadout> classes;
    explicit Catalog(const std::filesystem::path& assets);
    string describe() const;
    const Loadout& type(const string& id) const;
    Loadout customize(const Json& args) const;
};

struct Stats {
    std::uint64_t fired=0,launched=0,intercepted=0,hits=0,salvos=0,blocked=0;
    std::uint64_t bursts=0,fragments=0,interceptors=0,missile_kills=0;
    double fragment_hits=0.;
    double expected=0.,damage=0.,friendly=0.,neutral=0.;
};
struct Turret {
    Vec3 pointing{};
    int rounds=0;
    double loaded=0.,next_shot=0.,estimate=0.,last_training=0.;
    string state="tracking";
    Solution aim;
};
struct Ship {
    string id,name,target,primary;
    std::uint64_t generation=0,row_version=1;
    std::size_t slot=0;
    bool blue=false,neutral=false;
    const Row& motion(const State& s) const {
        if (s.ids.at(slot)!=id) throw std::logic_error("Flight roster changed");
        return s.rows.at(slot);
    }
    Loadout fit;
    std::vector<Turret> guns;
    std::map<string,double> health;
    double hp=0.,tube_ready=0.,burn_end=0.,next_action=0.;
    int queued=0;
    string queued_type,carrier,mission;
    string queued_missile,guard;
    bool contact_only=false;
    double beam_rate=0.;
    string beam_target;
    string fire_mode="economy",defense="screen",battery,priority="seeker";
    Vec3 bearing=bow;
    Stats stats;
    bool alive() const {return hp>0.;}
    void equip(const Loadout& design);
    int rounds() const;
    Cargo* cargo(const string& type);
    int stored(bool drones) const;
    bool damage(double amount,const string& component);
    BodySpec body(const Row& motion,Vec3 forward,double mass) const;
};
struct Member {
    Ship ship;
    Vec3 offset{};
};
struct Packet {
    string id,owner,target,phase;
    Row motion{};
    bool missile=false,blue=false,expanded=false;
    bool interceptor=false,contact_only=false;
    double count=0.,created=0.,mass=1.,next_guide=0.,eta=0.,miss=0.,damage=0.;
    std::vector<Member> members;
    Spread spread;
    double emitted=0.;
    Coverage covered;
    Vec3 demand{},lane{};
    std::set<string> passed;
    bool compact() const {return missile && !expanded;}
};
struct Entry {
    std::uint64_t serial=0;
    double time=0.;
    string kind,source,target;
    double amount=0.,detail=0.;
};
// A combat overlay on the flight world's existing bodies. No scene loader,
// pilot, independent flight clock or maneuver ledger.
struct SweptHulls;
struct Battle {
    Battle(Environment environment,std::uint64_t serial);
    std::unique_ptr<Battle> branch() const;
    Environment environment;
    static std::unique_ptr<Battle> attach(Host&,const Environment&,const Catalog&,const Json&,const Json&,
                                          std::uint64_t,const std::map<string,Ship>& drones={});
    std::uint64_t serial=0,event_sequence=0,packet_sequence=0,version=1,catalog_version=1;
    string result,reason;
    bool auto_pause=true,alert=false,enemy_active=true,all=false,assist=false;
    bool first_launch=false,first_harm=false;
    std::uint64_t ticks=0,missile_sequence=0,drone_sequence=0;
    double start=0.;
    State previous;
    std::map<string,Ship> ships;
    std::vector<Packet> packets;
    std::vector<Shell> shells;
    std::deque<Entry> history;
    std::vector<string> schedule;
    std::size_t turn=0;
    std::uint64_t evaluations=0;
    void record(double t,const string& kind,const string& source={},const string& target={},
                double amount=0.,double detail=0.);
    void hurt(Ship& victim,Ship* shooter,double amount,double t,const string& kind,double detail=0.);
    bool observe(Host& host,std::uint64_t after,bool boundary);
    void tick_weapons(Host& host,const State& state);
    void intercept_missiles(const State& s);
    void expand(const State& s);
    const Member* member(const string& id,const Packet** packet=nullptr) const;
    std::optional<Row> target_motion(const Packet& p,const State& s) const;
    string predict_missile(const State& s,const Json& args) const;
    std::size_t missiles_in_flight() const;
    void fly_packets(const State& state);
    void evaluate(double time);
    std::vector<Solution> aim_guns(const std::vector<Ship*>& ships,const State& s,
                                   std::vector<Sight> bays);
    void fire_gun(Ship& ship,const State& s);
    bool fire_missiles(Ship& ship,const State& s,const Solution& launch,bool automatic);
    void designate(Ship& ship,const State& s);
    std::vector<string> recipients(const Json& args) const;
    string order(Host& host,const Json& args);
    string deploy_drones(Host& host,const Json& args);
    void drone_pilot(Host& host,Ship& ship,const State& s);
    string status(const State& s,const Json& args) const;
    string solution(const State& s,const Json& args) const;

private:
    // Local Jolt sweeps own no ship motion. Only the committed endpoint
    // chords from the two SDK integrations enter this scratch world.
    orbit::World sweeps;
    std::vector<orbit::Handle> probes;
    std::uint64_t sweep_cursor=0;
    std::vector<orbit::Event> query_contacts(const State& state,const State& flight,
                                              const std::vector<std::size_t>& slots,const SweptHulls& targets);
};
double remaining_dv(double mass,double dry,double isp);
struct CloudTrial {
    const Ship* gunner;
    const Mount* mount;
    const Ship* target;
    Solution aim;
};
std::vector<Projection> forecast_clouds(const Environment&,const State&,const std::vector<CloudTrial>&);
Projection forecast_cloud(const Environment&,const Ship& gunner,const Mount& gun,const Ship& target,const State& s,const Solution& aim);
Row muzzle(const Ship& gunner,const Mount& gun,const State& s);
void guide(const Environment&,Packet& m,const State& previous,const Row& target,std::vector<orbit::Input>& inputs,double dt);
double fuse_range(const Packet& p);
void split_members(Packet& p,const Row& target,double radius,std::vector<Packet>& split);
std::optional<double> fuse_crossing(Vec3 relative_start,Vec3 displacement,double radius);
double laser_rate(double power,double distance,double period,double threshold);
} // namespace combat
