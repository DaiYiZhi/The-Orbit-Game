#include "battle.hpp"
#include <chrono>
#include <iostream>
#include <random>

namespace {
using namespace combat;
void expect(bool value,const string& explanation) {
    if (!value) throw std::runtime_error(explanation);
}
template<class F> void rejects(F fn) {
    try {fn();} catch (const std::invalid_argument&) {return;} catch (const Refusal&) {return;}
    throw std::runtime_error("invalid operation was accepted");
}
Json parse(const string& text) {return JsonParser(text).parse();}
constexpr double earth_radius=6371000., mu=G*5.97219e24;
std::vector<BodySpec> sky() {
    auto earth=particle("earth",{},mu/G);
    earth.gravity_mass_kg=earth.inertial_mass_kg;
    earth.radius_m=earth_radius;
    return {earth};
}
void gaussian() {
    Quaternion flat{0.,0.,0.,1.};
    const Cloud columns{{{20,0,0},{0,20,0},{0,0,0}}};
    auto p=project(columns,{40,40,40},flat,bow,{});
    expect(std::abs(p.area-400*pi)<1e-6 && std::abs(p.fraction+std::expm1(-200./400.0625))<1e-6,"centered Gaussian");
    auto wide=project(columns,{40,40,40},flat,bow,{100.,0,0});
    expect(wide.fraction<p.fraction && wide.fraction>0.,"off-axis Gaussian");
    auto nose=project(columns,{10,10,100},flat,bow,{});
    auto side=project(columns,{10,10,100},align(bow,starboard),bow,{});
    expect(side.fraction>4*nose.fraction && std::abs(side.area/nose.area-10.)<1e-6,"attitude projection");
    const Cloud ellipse{{{80,0,0},{0,3,0},{0,0,0}}};
    auto across=project(ellipse,{2,2,2},flat,bow,{0.,8.,0.});
    auto along=project(ellipse,{2,2,2},flat,bow,{8.,0.,0.});
    expect(along.fraction>20*across.fraction,"anisotropic projection");
}
void dispersion() {
    const double r=earth_radius+680000.;
    const double v=std::sqrt(mu/r);
    auto origin=row({r,0,0},{0,v-2300.,0});
    const double t=pi*std::sqrt(r*r*r/mu);
    // The local vertical points out of the XY orbital plane.
    auto cloud=Spread::launch(origin,align(bow,{0.,1.,0.}),{0.,1.,0.},2300.,{.002,.001,2.});
    expect(std::abs(vel(cloud.samples[2])[2])>2.29 && std::abs(vel(cloud.samples[0])[0])>4.59,
           "muzzle error basis");
    auto bodies=sky();
    cloud.append(bodies,"S");
    orbit::World w({},bodies);
    w.advance_to(t);
    auto final=w.state();
    cloud.read(final,"S",index(final,"S.0"));
    auto cols=cloud.columns();
    std::cout<<"Half orbit (s) "<<t<<", 1-sigma columns (m) "<<length(cols[0])<<" "<<length(cols[1])<<" "<<length(cols[2])<<"\n";
    expect(length(cols[1])<.02*2300.*.001*t && length(cols[0])>2300.*.002*t &&
           length(cols[2])>2.*2.*t,"orbital focusing and shear");
}

// Compare the six error trajectories against independent IAS15 trajectories.
// The reference counts geometric samples in the encounter plane, not impacts.
void samples() {
    const double r=earth_radius+700000.,speed=2450.,t=784.;
    const auto ship=row({r,0.,0.},{0.,5100.,0.});
    const Vec3 aim{0.,1.,0.};
    const Precision error{.000007,.000012,.031};
    auto spread=Spread::launch(ship,align(bow,aim),aim,speed,error);
    auto bodies=sky();
    spread.append(bodies,"sample");
    bodies.push_back(particle("center",row(pos(ship),vel(ship)+aim*speed)));
    const auto first=bodies.size();
    constexpr int count=8192;
    std::mt19937 engine(31);
    std::normal_distribution<double> noise;
    for (int j=0;j<count;++j) {
        auto dir=unit(Vec3{noise(engine)*error.az,1.,noise(engine)*error.el});
        bodies.push_back(particle("P"+std::to_string(j),row(pos(ship),vel(ship)+dir*(speed+noise(engine)*error.speed))));
    }
    orbit::World world({},bodies);
    world.advance_to(t);
    auto s=world.state();
    spread.read(s,"sample",index(s,"sample.0"));
    auto origin=pos(at(s,"center"));
    const Vec3 offset{9.,-13.,0.};
    int inside=0;
    for (int j=0;j<count;++j) {
        auto d=pos(s.rows.at(first+j))-origin-offset;
        if (d[0]*d[0]/(24.*24.)+d[1]*d[1]/(15.*15.)<=1.) ++inside;
    }
    double observed=double(inside)/count;
    const auto result=project(spread.columns(),{48.,30.,10.},{0.,0.,0.,1.},bow,offset);
    std::cout<<"IAS15 samples "<<count<<" observed="<<observed<<" predicted="<<result.fraction<<"\n";
    expect(result.fraction>.1 && result.fraction<.85 && std::abs(result.fraction-observed)<.018,"packet reference");
}

struct Session {
    Catalog catalog;
    Host host;
    std::unique_ptr<Battle> game;
    explicit Session(const std::filesystem::path& root):catalog(root/"orbit_game/assets/addons/orbit_combat/assets") {}
    Battle& load() {
        Environment env;
        env.spec.contacts=true;
        env.sources=sky();
        auto ships=sky();
        const double v=std::sqrt(mu/7011000.);
        auto a=particle("B01",row({7011000.,0.,0.},{0.,v,0.}),112000.);
        auto b=particle("R01",row({7023000.,0.,-290000.},{0.,v,1800.}),112000.);
        a.radius_m=b.radius_m=33.;
        ships.push_back(a);ships.push_back(b);
        host=Host(env.spec,ships);
        auto roster=parse(R"({"B01":{"name":"A","generation":1,"primary":"earth","dry_kg":82000,"fuel_kg":30000,"isp_s":990,"thrust_n":1050000},)"
                          R"("R01":{"name":"B","generation":1,"primary":"earth","dry_kg":82000,"fuel_kg":30000,"isp_s":990,"thrust_n":1050000}})");
        auto args=parse(R"({"teams":{},"blue":{"class":"line"},"red":{"class":"line"},"all":false,)"
                        R"("enemy_active":false,"auto_pause":false,"lead":"B01","target":"R01"})");
        game=Battle::attach(host,env,catalog,roster,args,1);
        return *game;
    }
    void step(double end) {
        while (host.time_s()<end && game->result.empty()) {
            auto before=host.coast_to(host.time_s()).last_sequence;
            const auto p=host.coast_to(std::min(host.time_s()+tick,end));
            game->observe(host,before,true);
            host.discard_events_through(p.last_sequence);
        }
    }
};

// Compare unlike flight times, target bodies and interleaved invalid
// queries. The oracle integrates each requested endpoint in its own World.
void salvos(Session& session) {
    auto& battle=session.load();
    auto s=session.host.state();
    const auto& env=battle.environment;
    const auto& a=battle.ships.at("B01");
    const auto& b=battle.ships.at("R01");
    std::vector<Sight> guns;
    std::vector<Coast> tracks;
    for (std::size_t i=0;i<49;++i) {
        const auto& gunner=(i%2?a:b);
        const auto& victim=(i%2?b:a);
        auto start=gunner.motion(s);
        start[0]+=i*45.;
        start[1]-=i*10.;
        if (i%9==3) start=row(pos(victim.motion(s))+Vec3{120.,35.,184.},vel(start));
        const auto speed=i%12==7?0.:5500.+67.*i;
        guns.push_back({gunner.primary,victim.id,start,speed});
        tracks.push_back({1.+(i*293)%780,{start,victim.motion(s)}});
    }
    auto mixed=tracks;
    propagate(env,s,mixed);
    const auto solutions=intercepts(env,s,guns);
    double residual=0.,sample_error=0.,bearing_error=0.;
    int valid=0;
    for (std::size_t i=0;i<guns.size();++i) {
        auto bodies=env.bodies(s);
        bodies.push_back(particle("probe",tracks[i].rows[0]));
        bodies.push_back(particle("track",tracks[i].rows[1]));
        orbit::World ref(env.interval(s.time_s,tracks[i].seconds),std::move(bodies));
        ref.advance_to(s.time_s+tracks[i].seconds);
        const auto flight=ref.state();
        for (std::size_t k=0;k<2;++k) {
            const auto& actual=mixed[i].rows[k];
            const auto& expected=flight.rows.at(1+k);
            sample_error=std::max(sample_error,length(pos(actual)-pos(expected)));
            expect(length(vel(actual)-vel(expected))<1.e-5,"dense velocity diverged");
        }
        const auto& gun=guns[i];
        const auto solo=intercept(env,s,gun);
        const auto& shot=solutions[i];
        expect(solo.valid==shot.valid,"fleet eligibility changed");
        if (!shot.valid) continue;
        ++valid;
        bearing_error=std::max(bearing_error,length(solo.aim-shot.aim));
        expect(std::abs(solo.seconds-shot.seconds)<1.e-5,"fleet time drift");
        auto verify=env.bodies(s);
        verify.push_back(particle("shot",row(pos(gun.muzzle),vel(gun.muzzle)+shot.aim*gun.speed)));
        verify.push_back(particle("target",at(s,gun.target)));
        orbit::World w(env.interval(s.time_s,shot.seconds),verify);
        w.advance_to(s.time_s+shot.seconds);
        const auto state=w.state();
        residual=std::max(residual,length(pos(at(state,"shot"))-pos(at(state,"target"))));
    }
    std::cout<<"Batched forecasts "<<valid<<"/"<<guns.size()<<" accepted, position="<<sample_error
             <<" m, delta direction="<<bearing_error<<", checked miss="<<residual<<" m\n";
    expect(valid==45 && sample_error<.001 && bearing_error<1.e-6 && residual<.25,"combined forecast drift");
}

// A deterministic oracle integrates the same normal distribution using
// vertical chords in world coordinates, independent of the overlap code.
void overlap() {
    const Cloud cloud{{{10.,0.,0.},{0.,10.,0.},{0.,0.,10.}}};
    const Quaternion pose{0.,0.,0.,1.};
    auto hull=[&](double x,double y,double r,Vec3 normal=bow) {
        return project(cloud,{2*r,2*r,2*r},pose,normal,{x,y,0.});
    };
    auto chord=[](double x,double center,double radius) {
        const double h=radius*radius-(x-center)*(x-center);
        return std::sqrt(std::max(0.,h));
    };
    auto oracle=[&](double x1,double r1,double x2,double r2) {
        constexpr int steps=100000;
        const double width=2.*r2/steps,sigma=std::sqrt(100.0625);
        double sum=0.;
        for (int i=0;i<steps;++i) {
            const double x=x2-r2+width*(i+.5);
            auto value=[&](double v){return std::erf(v/(std::sqrt(2.)*sigma));};
            sum+=std::max(0.,value(chord(x,x2,r2))-value(chord(x,x1,r1)))*
                std::exp(-.5*x*x/(sigma*sigma));
        }
        return sum*width/(std::sqrt(2.*pi)*sigma);
    };
    Coverage cover;
    const auto left=hull(-10.,0.,7.),right=hull(10.,0.,7.);
    expect(expose(cover,left)==left.fraction && expose(cover,right)==right.fraction,
           "disjoint receivers diluted one another");
    expect(expose(cover,left)==0. && expose(cover,hull(-10.,0.,4.))==0. && cover.size()==2,
           "duplicate or nested shadow charged twice");
    double worst=0.;
    for (auto params:std::vector<std::array<double,4>>{{-5.,8.,3.,8.},{0.,4.,0.,12.},{8.,9.,1.,9.},
            {-2.,9.,8.,15.},{1.,5.,2.,5.},{0.,10.,19.9,10.},{29.,20.,-3.,24.},{19.,5.,18.,3.}}) {
        const auto [x1,r1,x2,r2]=params;
        const double expected=oracle(x1,r1,x2,r2);
        cover.clear();
        const auto a=hull(x1,0.,r1),b=hull(x2,0.,r2);
        auto ab=expose(cover,a);
        const auto actual=expose(cover,b);
        ab+=actual;
        cover.clear();
        auto ba=expose(cover,b);
        ba+=expose(cover,a);
        std::cout<<"Cover x1="<<x1<<" x2="<<x2<<" visible="<<actual<<" reference="<<expected
                 <<" union_delta="<<ab-ba<<"\n";
        worst=std::max({worst,std::abs(actual-expected),std::abs(ab-ba)});
    }
    expect(worst<.0002,"area-weighted overlap error");
    cover.clear();
    auto a=hull(-4.,0.,10.),b=hull(4.,0.,10.),c=hull(0.,0.,8.);
    expose(cover,a);expose(cover,b);
    expect(expose(cover,c)<.00001,"two foreground silhouettes failed to cover a third");
    // Distinct crossing directions share the same original ray variables.
    // The common Y marginal is integrated independently.
    const double r=10./std::sqrt(100.0625);
    double expected=0.;
    for (int i=0;i<100000;++i) {
        const double y=(i+.5)*r/100000.;
        const double p=std::erf(std::sqrt(.5*(r*r-y*y)));
        expected+=std::sqrt(2./pi)*std::exp(-.5*y*y)*p*(1.-p)*r/100000.;
    }
    cover.clear();
    expose(cover,hull(0.,0.,10.));
    const auto visible=expose(cover,hull(0.,0.,10.,starboard));
    std::cout<<"Perpendicular mask visible="<<visible<<" reference="<<expected<<"\n";
    expect(std::abs(visible-expected)<.0003,"3D overlap double counted shared errors");
}

// Compare the moving, oriented silhouette union with independent Gaussian
// points. These samples are test data only, never spawned as game bodies.
void tilted_masks() {
    const Cloud cloud{{{17.,2.,-.5},{.5,12.,2.5},{1.,1.,9.}}};
    const Vec3 size{15.,9.,34.};
    std::vector<Projection> items;
    for (int i=0;i<14;++i) {
        const double t=2.*pi*i/14.;
        Vec3 direction=unit({.28*std::cos(2.*t),.42*std::sin(t),-1.});
        const Vec3 r{15.*std::cos(t),11.*std::sin(t),.2*i};
        items.push_back(project(cloud,size,align(bow,unit({std::cos(t),std::sin(t),-.4})),
                                direction,r-direction*dot(r,direction)));
    }
    const auto last=project(cloud,{40.,30.,24.},align(bow,{0.,1.,0.}),bow,{});
    items.push_back(last);
    const auto contains=[](const Footprint& f,Vec3 q) {
        const double x=(dot(f.u,q)-f.x)/f.a,y=(dot(f.v,q)-f.y)/f.b;
        return x*x+y*y<=1.;
    };
    std::vector<int> counts(items.size());
    std::mt19937 engine(4973);
    std::normal_distribution<double> normal;
    constexpr int n=1000000;
    for (int i=0;i<n;++i) {
        const Vec3 ray{normal(engine),normal(engine),normal(engine)};
        for (std::size_t k=0;k<items.size();++k)
            if (contains(items[k].footprint,ray)) {++counts[k];break;}
    }
    double sum=0.,reference=0.,worst=0.,reverse=0.;
    Coverage cover;
    for (std::size_t i=0;i<items.size();++i) {
        const double p=expose(cover,items[i]),q=counts[i]/double(n);
        worst=std::max(worst,std::abs(p-q));
        sum+=p;
        reference+=q;
    }
    cover.clear();
    for (auto it=items.rbegin();it!=items.rend();++it) reverse+=expose(cover,*it);
    std::cout<<"Moving masks count="<<items.size()<<", total="<<sum<<", reverse="<<reverse
        <<", samples="<<n<<", observed="<<reference<<", worst="<<worst<<"\n";
    expect(worst<.002 && std::abs(sum-reference)<.003 && std::abs(sum-reverse)<.003,
           "tilted union differs from independent sample");
}
// Dense and repeated screens must not hide earlier gaps, leak through
// overlapping silhouettes or contaminate a formation/deployment fork.
void dense_overlap() {
    const Cloud cloud{{{10.,0.,0.},{0.,10.,0.},{0.,0.,10.}}};
    std::vector<Projection> stack;
    for (int i=0;i<64;++i) {
        const double t=2.*pi*i/64.;
        stack.push_back(project(cloud,{16.,16.,16.},{0.,0.,0.,1.},unit({.18*std::sin(t),0.,-1.}),
                                {9.*std::cos(t),9.*std::sin(t),0.}));
    }
    Coverage cover;
    double union_area=0.;
    for (const auto& p:stack) union_area+=expose(cover,p);
    expect(cover.cache && union_area>0. && union_area<=1.,"dense union not accumulated");
    auto copy=cover;
    const auto added=project(cloud,{21.,21.,21.},{0.,0.,0.,1.},bow,{10.,6.,0.});
    const double second=expose(copy,added),first=expose(cover,added);
    expect(first>0. && second==first && expose(cover,added)==0.,"forked screen mutation");
    constexpr int n=1000000;
    std::mt19937 engine(913);
    std::normal_distribution<double> normal;
    int hits=0;
    for (int i=0;i<n;++i) {
        const Vec3 q{normal(engine),normal(engine),normal(engine)};
        for (const auto& p:stack) {
            const auto& f=p.footprint;
            const double x=(dot(f.u,q)-f.x)/f.a,y=(dot(f.v,q)-f.y)/f.b;
            if (x*x+y*y<=1.) {++hits;break;}
        }
    }
    const double counted=hits/double(n);
    std::cout<<"Dense screen count=64 measured="<<union_area<<" reference="<<counted<<" samples="<<n<<"\n";
    expect(std::abs(union_area-counted)<.003,"dense occlusion lost fluence");
}

void benchmark_masks() {
    using Clock=std::chrono::steady_clock;
    const Cloud cloud{{{10.,0.,0.},{0.,10.,0.},{0.,0.,10.}}};
    const auto hull=[&](double x,double y,double radius,double tilt) {
        return project(cloud,{radius*2.,radius*2.,radius*2.},{0.,0.,0.,1.},unit({tilt,0.,-1.}),{x,y,0.});
    };
    // Keep preparation outside the timed region. Reuse the packet storage
    // for independent salvos, just as the game reuses it across encounters.
    const auto run=[&](const string& name,const std::vector<Projection>& list,int repetitions) {
        std::vector<double> samples;
        Coverage seen;
        double accumulated=0.;
        for (int k=-1;k<11;++k) {
            const auto begin=Clock::now();
            for (int r=0;r<repetitions;++r) {
                seen.clear();
                for (const auto& shape:list) accumulated+=expose(seen,shape);
            }
            const auto us=std::chrono::duration<double,std::micro>(Clock::now()-begin).count()/repetitions;
            if (k>=0) samples.push_back(us);
        }
        std::sort(samples.begin(),samples.end());
        std::cout<<"union case="<<name<<" ships="<<list.size()<<" reps="<<repetitions<<" median_us="<<samples[5]
                 <<" max_us="<<samples.back()<<" expected_fraction="<<accumulated/(12.*repetitions)<<"\n";
    };
    auto a=hull(-5.,0.,8.,0.);
    for (int i=0;i<=128;++i) {
        const auto b=hull(-5.+i*.25,0.,8.,0.);
        Coverage covered;
        const auto first=expose(covered,a);
        const auto second=expose(covered,b);
        std::cout<<"gap "<<i*.25<<" "<<first<<" "<<b.fraction<<" "<<second<<"\n";
    }
    run("single",{a},100000);
    run("disjoint",{a,hull(12.,0.,8.,0.)},20000);
    run("identical",{a,a},20000);
    run("partial",{a,hull(3.,0.,8.,0.)},500);
    run("small_tilt",{a,hull(3.,0.,8.,.001)},500);
    run("large_tilt",{a,hull(3.,0.,8.,.45)},20);
    for (int count:{8,32,64}) {
        std::vector<Projection> stack;
        for (int i=0;i<count;++i) {
            const double t=2.*pi*i/count;
            stack.push_back(hull(9.*std::cos(t),9.*std::sin(t),8.,.18*std::sin(t)));
        }
        run("dense",stack,1);
    }
}

void crossfire(Session& s) {
    // The two gun solutions must match even when a moving third vessel
    // will absorb the centre of the volley halfway down the path.
    auto& flight=s.load();
    auto env=flight.environment;
    auto bodies=sky();
    const Vec3 start{7011000.,0.,0.},velocity{0.,7550.,0.};
    for (auto id:{"B01","R01","N01"}) {
        const string key=id;
        const double z=key=="B01"?0.:key=="R01"?-1200.:-600.;
        auto r=key=="N01"?row(start+Vec3{-35.,0.,z},velocity+Vec3{100.,0.,0.}):row(start+Vec3{0.,0.,z},velocity);
        auto body=particle(key,r,112000.);
        body.radius_m=12.;
        bodies.push_back(body);
    }
    auto bindings=parse(R"({"B01":{"name":"A","generation":1,"primary":"earth","dry_kg":82000,"fuel_kg":30000,"isp_s":990,"thrust_n":1050000}})");
    for (auto id:{"R01","N01"}) bindings.object[id]=bindings.at("B01");
    auto options=parse(R"({"teams":{},"blue":{"class":"line"},"red":{"class":"line"},"all":false,)"
                       R"("enemy_active":false,"auto_pause":false,"lead":"B01","target":"R01"})");
    auto load=[&](bool crossing) {
        auto specs=bodies;
        if (!crossing) specs.pop_back();
        s.host=Host(env.spec,specs);
        s.game=Battle::attach(s.host,env,s.catalog,bindings,options,1);
        for (auto& [_,hull]:s.game->ships) {
            hull.fit.lasers.clear();hull.fit.pd=0.;hull.fire_mode="hold";
            hull.fit.size={20.,20.,20.};
        }
        auto& gunner=s.game->ships.at("B01");
        auto& mount=gunner.fit.mounts.front();
        mount.position={};
        mount.speed=6000.;
        mount.precision={.001,.001,0.};
        mount.burst=100;
        mount.slew=100.;
        gunner.fire_mode="single";
        gunner.battery=mount.id;
        const auto request=parse(R"({"ship":"B01","target":"R01","gun":"fore"})");
        return s.game->solution(s.host.state(),request);
    };
    const auto unobstructed=load(false);
    expect(parse(unobstructed).at("valid").kind=='t',"expected live shot");
    s.step(.5);
    const auto& clear=s.game->ships.at("R01");
    const auto direct=clear.fit.hp-clear.hp;
    expect(direct>1.,"unobstructed shot did not reach target");
    expect(load(true)==unobstructed,"third vessel changed pairwise fire control");
    auto& b=*s.game;
    expect(b.ships.at("N01").neutral && b.schedule.size()==2,"neutral entered fire control");
    rejects([&]{b.order(s.host,parse(R"({"kind":"target","ships":["B01"],"target":"N01"})"));});
    s.step(.5);
    auto& target=b.ships.at("R01");
    auto& neutral=b.ships.at("N01");
    const auto out=parse(b.status(s.host.state(),parse("{}")));
    std::cout<<"Pair aim identical, unblocked="<<direct<<", crossing="<<neutral.fit.hp-neutral.hp
             <<", behind="<<target.fit.hp-target.hp<<"\n";
    expect(neutral.hp<neutral.fit.hp && target.hp==target.fit.hp && out.at("rows").array.size()==2 &&
           out.at("collateral").array.size()==1 && out.at("stats").at("neutral_hp").numeric()>0. &&
           b.ships.at("B01").stats.expected<=100. && b.ships.at("N01").stats.fired==0,
           "crossing ship escaped the cloud or left the rear exposed");
    auto frame=s.host.state();
    auto& source=b.ships.at("B01");
    frame.rows[neutral.slot]=row(start+bow*600.,velocity);
    frame.rows[target.slot]=row(start+bow*1200.,velocity);
    frame.rows[source.slot]=row(start,velocity);
    source.fit.lasers={{"laser",10.,600.,bow,pi}};
    neutral.fit.laser_threshold=2.;
    target.fit.laser_threshold=0.;
    const auto before=neutral.hp;
    b.intercept_missiles(frame);
    expect(source.beam_target=="N01" && before-neutral.hp==.625 && target.fit.hp==target.hp,
           "laser missed the intervening hull");
    neutral.fit.laser_threshold=2.5;
    b.intercept_missiles(frame);
    expect(before-neutral.hp==.625 && target.hp==target.fit.hp,"opaque hull below threshold passed laser");
    frame.rows[neutral.slot][0]+=40.;
    b.intercept_missiles(frame);
    expect(source.beam_target=="R01" && target.hp<target.fit.hp,"beam stayed on former obstruction");
    // Across separate steps, an intercepted band must not refill. Request
    // the selected packet's original-error masks without broadcasting them.
    const auto fixed=load(true);
    expect(fixed==unobstructed,"configuration mutated on reload");
    auto& scene=*s.game;
    auto& gunner=scene.ships.at("B01");
    gunner.fit.mounts.front().precision={.022,.021,1.};
    gunner.fit.mounts.front().speed=3500.;
    s.step(.5);
    expect(scene.packets.size()==1 && scene.packets[0].covered.size()==1,"missing first footprint");
    const auto first_count=scene.packets.front().count;
    expect(first_count>0. && first_count<100.,"expected partially depleted cloud");
    const auto normal_status=parse(scene.status(s.host.state(),parse("{}")));
    const auto read=parse(scene.status(s.host.state(),parse(R"({"packet":"C1"})")));
    expect(!has(normal_status.at("packets").array.at(0),"shadows") &&
           read.at("packets").array.at(0).at("shadows").array.size()==1,"inspection sent the wrong footprints");
    s.step(.75);
    expect(gunner.stats.expected<=100. && scene.packets.size()==1 &&
           scene.packets.front().count<=first_count && scene.packets.front().passed.count("R01") &&
           std::abs(gunner.stats.expected+scene.packets.front().count-100.)<1.e-10,"packet budget drift across ticks");
    // A crossing outside both endpoint spheres must still reach a real
    // Jolt sweep. Compare the indexed result to an unfiltered SDK world.
    for (double offset:{0.,19.}) {
        bodies.back().position_m={start[0]-1875.,offset,-600.};
        bodies.back().velocity_m_s=velocity+Vec3{5000.,0.,0.};
        load(true);
        auto& world=*s.game;
        world.ships.at("B01").fire_mode="hold";
        s.step(tick);
        auto& owner=world.ships.at("B01");
        Packet p;
        p.id="M1";p.owner=owner.id;p.target="R01";p.missile=true;p.expanded=true;p.contact_only=true;
        p.count=1.;p.blue=true;p.phase="coast";
        p.motion=row(pos(owner.motion(world.previous))+bow*100.,velocity+bow*4000.);
        Member m;
        m.ship.equip(*owner.fit.cargo.front().craft);
        m.ship.fit.thrust=0.;
        m.ship.primary="earth";m.ship.id=p.id;m.ship.blue=true;
        p.mass=m.ship.fit.dry+m.ship.fit.fuel;
        p.members.push_back(m);
        world.packets.push_back(p);
        auto oracle_bodies=sky();
        for (auto& obj:oracle_bodies) {
            obj.position_m=pos(at(world.previous,obj.id));
            obj.velocity_m_s=vel(at(world.previous,obj.id));
        }
        for (auto& [id,body]:world.ships) {
            auto craft=particle(id,body.motion(world.previous),112000.);
            craft.radius_m=body.fit.radius;
            oracle_bodies.push_back(craft);
        }
        auto rocket=particle(p.id,p.motion,p.mass);
        rocket.radius_m=m.ship.fit.radius;
        oracle_bodies.push_back(rocket);
        auto spec=env.spec;
        spec.initial_time_s=tick;
        orbit::World reference(spec,oracle_bodies);
        reference.advance_to(.5);
        bool crossed=false;
        for (const auto& event:reference.events(0,"contact.begin")) {
            auto names=event.bodies;
            std::sort(names.begin(),names.end());
            if (names==std::vector<string>{"M1","N01"}) crossed=true;
        }
        s.step(.5);
        expect(crossed==(offset==0.) && (owner.stats.hits==1)==crossed &&
               (owner.stats.neutral>0.)==crossed && world.ships.at("R01").hp==440.,
               "Jolt sweep filtering lost a crossing or accepted a near miss");
    }
}

// Apply a skipped batch of row deltas to an old roster and compare with
// a full read at the same epoch. Wrong sessions and changed catalogs resync.
void roster_delta(Session& s) {
    auto& b=s.load();
    auto& source=b.ships.at("B01");
    auto& target=b.ships.at("R01");
    source.fit.lasers={{"wide",10.,1.e8,bow,pi}};
    source.fire_mode="hold";
    auto get=[&](double after=0.,int serial=1) {
        return parse(b.status(s.host.state(),parse("{\"sortie\":"+num(serial)+",\"rows_since\":"+num(after)+"}")));
    };
    const auto full=get();
    const auto base=full.at("version").numeric();
    expect(get(base).at("rows").array.empty() && get(base,0).at("rows").array.size()==2 &&
        get(base+300).at("rows").array.size()==2,"invalid roster delta accepted");
    s.step(.75);
    const auto updated=get();
    const auto diff=get(base);
    expect(target.hp<target.fit.hp && source.beam_rate>0. && diff.at("rows_since").numeric()==base &&
        stringify(diff.at("rows"))==stringify(updated.at("rows")),"skipped readings lost a target or exposure");
    auto seq=updated.at("version").numeric();
    source.fit.lasers.clear();
    s.step(1.);
    const auto final=get(seq);
    expect(final.at("rows").array.size()==1 && final.at("rows").array[0].array[0].string()=="B01" &&
        final.at("rows").array[0].array[6].numeric()==0.,"laser off did not clear compact marker");
}

void editor(Session& s) {
    for (const auto& value:s.catalog.classes) {
        auto j=parse(describe_loadout(value));
        const auto result=read_design(j);
        expect(result.id==value.id && result.cargo.size()==2 && result.cargo.at(0).craft->missile &&
               result.cargo.at(1).craft->drone && result.mounts.size()==2,"definition round-trip");
        j.object["extensions"]=parse(R"({"test.editor":{"stable":44,"tags":["blue",true]}})");
        expect(parse(describe_loadout(read_design(j))).at("extensions").at("test.editor").at("stable").numeric()==44,
               "editor extension lost");
        j.object["bay"].object["capacity"]=parse("1");
        rejects([&]{read_design(j);});
        j=parse(describe_loadout(value));
        j.object["guns"].array[1].object["id"]=j.at("guns").array[0].at("id");
        rejects([&]{read_design(j);});
        j=parse(describe_loadout(value));
        j.object["guns"].array[0].object["axis"]=parse("[0,0,0]");
        rejects([&]{read_design(j);});
        j=parse(describe_loadout(value));
        j.object["bay"].object["cargo"].array[0].object["craft"].object["role"]=parse("\"ship\"");
        rejects([&]{read_design(j);});
        j=parse(describe_loadout(value));
        j.object["schema"]=parse("\"orbit_combat.ship.v2\"");
        rejects([&]{read_design(j);});
    }
    const auto v2=parse(R"({"schema":"the_orbit_game.ship-type.v2","id":"test","name":"模型",
        "hull":{"dimensions_m":{"width":5,"length":37,"height":5},"collision":{"radius_m":19}},
        "mass":{"model":"tanks.v1","dry_mass_kg":3200,"tanks":{"t1":{"capacity_kg":200,"initial_kg":100}}},
        "systems":{"drive":{"isp_s":310,"thrust_n":32000}},"components":{"a":{"name":"A"},"b":{"name":"B"}},
        "combat":{"parts":{"hull":{"max_hp":221,"threshold":2}},"laser":{"strength":99}},
        "extensions":{"orbit.turret_lasers":{"version":1,"half_distance_m":5000,
        "turrets":{"part.a":{"strength":10,"enabled":true},"part.b":{"strength":90,"enabled":false}}}}})");
    auto design=from_designer(s.catalog.type("line"),v2);
    expect(design.hp==221 && design.laser_threshold==2 && design.lasers.size()==1 &&
           design.lasers[0].period==10000. && design.lasers[0].power==10 && design.fuel==100,"v2 import");
}

void lasers(Session& s) {
    auto& b=s.load();
    auto frame=s.host.state();
    const auto i=index(frame,"B01"),j=index(frame,"R01");
    auto& shooter=b.ships.at("B01");
    auto& target=b.ships.at("R01");
    frame.rows[i]=row({7000000.,0.,0.},{});
    frame.rows[j]=row({7000000.,10000.,0.},{});
    target.fit.laser_threshold=2.;
    shooter.fit.lasers={{"a",10.,10000.,bow,pi},{"b",8.,10000.,bow,pi},{"c",7.,10000.,bow,pi}};
    for (int k=0;k<4;++k) b.intercept_missiles(frame);
    expect(target.fit.hp-target.hp==2.5 && shooter.beam_rate==2.5,"threshold applied to sum or subtracted");
    const auto before=target.hp;
    frame.rows[j]=row({-7000000.,0.,0.},{});
    shooter.fit.lasers[0].period=1e9;
    b.intercept_missiles(frame);
    expect(target.hp==before,"laser through planet");
    // The centre itself is at exactly the threshold. Only the last member
    // is close enough to take damage, even while all share one trajectory.
    Packet cohort;
    cohort.id="S1";
    cohort.target=shooter.id;
    cohort.missile=true;
    cohort.motion=row({7000000.,10000.,0.},{});
    cohort.count=3.;
    for (double y:{5000.,0.,-5000.}) {
        Member m;
        m.ship.id="M"+std::to_string(cohort.members.size()+1);
        m.ship.equip(*target.fit.cargo.front().craft);
        m.ship.fit.laser_threshold=2.5;
        m.ship.health.at("drive")=2.5;
        m.offset={0.,y,0.};
        cohort.members.push_back(m);
    }
    b.packets.push_back(cohort);
    shooter.fit.pd=10.;
    shooter.fit.pd_period=10000.;
    shooter.priority="drive";
    shooter.defense="self";
    b.intercept_missiles(frame);
    const auto& survivors=b.packets.front().members;
    expect(shooter.beam_target=="M3" && shooter.beam_rate==5. && survivors.size()==3 &&
        survivors[2].ship.health.at("drive")==1.25,"point defense used representative location");
    b.intercept_missiles(frame);
    b.intercept_missiles(frame);
    expect(survivors.size()==2 && survivors[0].ship.id=="M1" && survivors[1].ship.id=="M2" &&
        survivors[1].ship.health.at("drive")==2.5 && shooter.beam_rate==0. && shooter.stats.intercepted==1 &&
        b.history.back().kind=="detonate" && b.history.back().source=="M3","wrong missile removed or threshold ignored");
}

// Launch a hostile, compact packet with an explicit lane for the selected
// member. No simulation-only fixture is needed in the delivered game.
Packet incoming(const State& s,const Ship& blue,const Ship& red,double range,double speed,int count=1) {
    Packet threat;
    threat.id="S900";
    threat.owner=red.id;
    threat.target=blue.id;
    threat.phase="coast";
    threat.missile=true;
    threat.blue=false;
    threat.count=count;
    threat.motion=row(pos(blue.motion(s))+bow*range,vel(blue.motion(s))-bow*speed);
    for (int i=0;i<count;++i) {
        Member m;
        m.ship.id="M"+std::to_string(900+i);
        m.ship.primary="earth";
        m.ship.equip(*red.fit.cargo.front().craft);
        m.ship.fit.thrust=0.;
        m.ship.carrier=red.id;
        m.ship.target=blue.id;
        m.offset={5.*i,0.,0.};
        threat.mass=m.ship.fit.dry+m.ship.fit.fuel;
        threat.members.push_back(m);
    }
    return threat;
}


// Solid-angle and flight-time oracles independent of the combat event loop.
void shell_geometry() {
    auto cloud=[](){
        Shell f;
        f.emitted=1.e6;
        f.power=.01;
        f.speed=100.;
        f.range=100.;
        f.seed();
        return f;
    };
    auto body=[](Vec3 start,Vec3 delta,double radius,std::size_t id){
        return Receiver{start,delta,{2.*radius,2.*radius,2.*radius},{0.,0.,0.,1.},id};
    };
    const auto expected=[](double r,double d){return .5*(1.-std::sqrt(1.-r*r/(d*d)));};
    auto s=cloud();
    std::vector<Receiver> pair={body({0.,0.,30.},{},3.,0),body({0.,0.,-30.},{},3.,1),
        body({30.,0.,0.},{},3.,2),body({60.,0.,0.},{},4.,3)};
    expect(sweep_shell(s,0.,.2,pair).empty() && s.remaining==s.emitted,"instant damage before expanding shell arrived");
    auto hit=sweep_shell(s,.2,.4,pair);
    expect(hit.size()==3,"isotropic front/back/side coverage");
    double total=0.;
    for (const auto& event:hit) {
        const auto f=event.fragments/s.emitted;
        std::cout<<"Shell: P="<<f<<" ref="<<expected(3.,30.)<<" t="<<event.time<<" id="<<event.slot<<"\n";
        total+=event.fragments;
        expect(std::abs(f-expected(3.,30.))<.000004 && event.slot!=3 &&
               event.time>=.27 && event.time<.3,"stationary sphere solid angle or timing");
    }
    std::cout<<"Hollow shell fraction="<<hit[0].fragments/s.emitted<<" analytic="<<expected(3.,30.)
             <<" front="<<hit[0].fragments<<" rear="<<hit[1].fragments<<" side="<<hit[2].fragments<<"\n";
    expect(sweep_shell(s,.4,1.,pair).empty() && std::abs(total+s.remaining-s.emitted)<.0001,
           "sphere shadow, duplicate or lost angular mass");
    auto whole=cloud();
    const auto merged=sweep_shell(whole,0.,1.,pair);
    expect(merged.size()==3 && std::abs(whole.remaining-s.remaining)<.001,"sweep changed under timestep subdivision");
    auto interior=cloud();
    expect(sweep_shell(interior,.5,.8,{body({10.,0.,0.},{5.,0.,0.},1.,0)}).empty(),"the hollow interior still burned");
    auto escape=cloud();
    expect(sweep_shell(escape,0.,1.,{body({20.,0.,0.},{120.,0.,0.},1.,0)}).empty(),"a faster receding target was struck");
    auto transient=cloud();
    auto crossing=sweep_shell(transient,0.,1.,{body({0.,0.,50.},{0.,0.,-200.},2.,0)});
    expect(crossing.size()==2 && crossing[0].fragments>0. && crossing[1].fragments>0. &&
           crossing[0].time>.15 && crossing[0].time<.18 && crossing[1].time>.46 && crossing[1].time<.54,
           "fast crossing through both sides missed");
    auto moving=cloud();
    const auto travel=sweep_shell(moving,0.,1.,{body({10.,0.,30.},{-40.,35.,-15.},4.,0)});
    expect(travel.size()==1,"moving target missed entirely");
    // Independent uniform solid-angle counts using the angular silhouette
    // of relative velocities for a sphere, plus energy weighting.
    std::mt19937 rnd(749);
    std::normal_distribution<double> normal;
    double fraction=0.,power=0.;
    const Vec3 start{10.,0.,30.},velocity{-40.,35.,-15.};
    constexpr int samples=1000000;
    for (int k=0;k<samples;++k) {
        const auto ray=unit({normal(rnd),normal(rnd),normal(rnd)})*100.-velocity;
        const double tau=dot(ray,start)/dot(ray,ray);
        if (tau<0. || tau>1. || length(start-ray*tau)>4.) continue;
        fraction+=1./samples;
        power+=kinetic_scale(length(ray))/samples;
    }
    std::cout<<"Moving shell probability="<<travel.front().fragments/moving.emitted<<" samples="<<fraction
             <<" time="<<travel.front().time<<" s\n";
    expect(std::abs(fraction-travel.front().fragments/moving.emitted)<.0003 &&
           std::abs(power-travel.front().damage/(moving.emitted*moving.power))<.0001,"moving shell vs oracle");
    auto reverse=cloud();
    std::reverse(pair.begin(),pair.end());
    const auto other=sweep_shell(reverse,0.,1.,pair);
    expect(other.size()==3 && std::abs(whole.remaining-reverse.remaining)<.001,"occlusion depends on ID order");
    auto limited=cloud();
    limited.range=7.;
    expect(sweep_shell(limited,0.,.07,{body({9.,0.,0.},{},1.,0)}).empty(),"shell exceeded range");
    auto screen=cloud();
    auto partly=sweep_shell(screen,0.,1.,{body({1.2,.3,15.},{},.35,0),body({0.,0.,35.},{},5.,1)});
    const double near_cut=expected(.35,length({1.2,.3,15.}));
    expect(partly.size()==2 && std::abs(partly[0].fragments/screen.emitted-near_cut)<.000004 &&
           std::abs(partly[1].fragments/screen.emitted-expected(5.,35.)+near_cut)<.000004,
           "small intervening hull lost inside the rear silhouette");
}

void warheads(Session& s) {
    auto d=parse(describe_loadout(*s.catalog.type("line").cargo.front().craft));
    auto& w=d.object["warhead"].object;
    auto baseline=read_design(d);
    expect(baseline.warhead.fragments>0 && baseline.warhead.range>baseline.warhead.proximity,
           "missing missile defaults in catalog");
    w["fragment_count"]=parse("1000000");
    w["fragment_damage_hp"]=parse("0.0001");
    auto roundtrip=read_design(parse(describe_loadout(read_design(d))));
    expect(roundtrip.warhead.fragments==1000000 && roundtrip.warhead.fragment_damage==.0001,
           "editor did not preserve fragment load");
    w["fragment_count"]=parse("1.1");
    rejects([&]{read_design(d);});
    w["fragment_count"]=parse("0");
    rejects([&]{read_design(d);});
    w["fragment_count"]=parse("200");
    w["fragment_range_m"]=parse("1");
    rejects([&]{read_design(d);});
    d.object["warhead"]=parse(R"({"damage_hp":41})");
    auto legacy=read_design(parse(describe_loadout(read_design(d))));
    expect(legacy.warhead.proximity==0. && legacy.warhead.fragments==0 && legacy.damage==41.,"old direct-hit design lost");

    const auto crossing=fuse_crossing({0.,0.,100.},{0.,0.,-500.},20.);
    expect(crossing && std::abs(*crossing-.16)<1.e-10 && !fuse_crossing({21.,0.,100.},{0.,0.,-500.},20.) &&
           !fuse_crossing({0.,0.,100.},{0.,0.,10.},20.) && !fuse_crossing({},{},0.),"between-frame trigger");
    for (bool clip:{false,true}) {
        auto& b=s.load();
        auto& blue=b.ships.at("B01");
        auto& red=b.ships.at("R01");
        blue.fire_mode="hold";blue.fit.pd=0.;blue.fit.lasers.clear();
        Packet p=incoming(s.host.state(),blue,red,400.,3900.);
        p.members.front().ship.fit.warhead=roundtrip.warhead;
        if (clip) p.motion[0]+=60.;
        b.packets.push_back(p);
        const auto t=s.host.state();
        const auto prior=b.status(t,parse("{}"));
        rejects([&]{b.predict_missile(t,parse(R"({"missile":"M900","version":9,"horizon_s":2})"));});
        rejects([&]{b.predict_missile(t,parse(R"({"missile":"M999","version":1,"horizon_s":2})"));});
        const auto predicted=parse(b.predict_missile(t,parse(R"({"missile":"M900","version":1,"horizon_s":2})")));
        expect(b.status(s.host.state(),parse("{}"))==prior && s.host.time_s()==0.,"prediction altered live engagement");
        s.step(.25);
        if (!clip) {
            const auto& estimate=predicted.at("shell");
            expect(estimate.at("delay_s").numeric()>0. && estimate.at("expected").numeric()>0. &&
                   std::abs(estimate.at("expected").numeric()-red.stats.fragment_hits)<.001*red.stats.fragment_hits,
                   "predicted moving shell dose diverged from the unobstructed target");
            const auto it=std::find_if(b.history.begin(),b.history.end(),[](const auto& e){return e.kind=="burst_fuze";});
            expect(it!=b.history.end() && std::abs(it->time-predicted.at("flight_s").numeric())<1.e-6 &&
                   std::abs(it->detail-42.)<1.e-6,"predicted crossing or live trigger epoch drifted");
        }
        expect(red.stats.hits==0 && red.stats.bursts==(clip?0u:1u) && (blue.hp<blue.fit.hp)==!clip &&
               red.stats.fragments==(clip?0u:1000000u) && red.stats.fragment_hits<=1000000. &&
               (predicted.at("reason").string()=="fuse")==!clip,"proximity, fragment or duplicate contact");
        if (!clip) std::cout<<"Proximity one step: "<<red.stats.fragments<<" fragments expected="
            <<red.stats.fragment_hits<<" damage="<<blue.fit.hp-blue.hp<<" direct="<<red.stats.hits<<"\n";
    }
    // The rocket bursts just before the boundary. The carrier's orbital
    // translation must be inherited, while the shell radius alone grows.
    auto& b=s.load();
    auto& me=b.ships.at("B01");
    auto& other=b.ships.at("R01");
    me.fit.pd=0.;
    me.fire_mode="hold";
    me.fit.lasers.clear();
    me.fit.size={4.,4.,4.};
    auto p=incoming(s.host.state(),me,other,300.,800.);
    auto& payload=p.members.front().ship.fit.warhead;
    payload.proximity=101.;
    payload.range=300.;
    payload.fragment_speed=300.;
    payload.fragments=100000;
    payload.fragment_damage=.001;
    b.packets.push_back(p);
    s.step(tick);
    expect(b.packets.empty() && b.shells.size()==1 && other.stats.bursts==1 && other.stats.fragment_hits==0. &&
           me.hp==me.fit.hp && b.shells.front().radius(tick)<2.,"delayed shell applied premature damage");
    const auto branch=b.branch();
    const auto trace=parse(b.status(s.host.state(),parse("{}")));
    expect(trace.at("shells").array.size()==1 && trace.at("shells").array[0].at("radius_m").numeric()<2. &&
           trace.at("shells").array[0].at("remaining").numeric()==100000.,"late fragment status");
    expect(branch->shells.size()==1 && branch->shells.front().epoch==b.shells.front().epoch,"branch lost live shell");
    const auto t0=b.shells.front().epoch;
    const auto v=vel(b.shells.front().motion)-vel(me.motion(b.previous));
    expect(std::abs(length(v)-800.)<.01,"shell failed to inherit missile translation");
    s.step(.5);
    const auto record=std::find_if(b.history.begin(),b.history.end(),[](auto& e){return e.kind=="fragments";});
    if (record!=b.history.end()) std::cout<<"First orbital dose t="<<record->time<<" burst="<<t0<<" hp="<<me.hp
        <<" branch="<<branch->shells.front().remaining<<"\n";
    expect(record!=b.history.end() && record->time>t0+.08 && record->time<t0+.10 && me.hp<me.fit.hp &&
           other.stats.hits==0 && branch->shells.front().remaining==100000.,"wrong moving shell arrival time or branch");
    const auto damage=other.stats.damage;
    std::cout<<"Orbital shell burst="<<t0<<" hit="<<record->time<<" delta_velocity="<<length(v)<<" m/s\n";
    s.step(1.5);
    expect(b.shells.empty() && other.stats.damage==damage,"late shell damage or expired shell retained");
}

void defense_flight(Session& s) {
    for (int mode=0;mode<3;++mode) {
        auto& b=s.load();
        auto& me=b.ships.at("B01");
        auto& other=b.ships.at("R01");
        me.fire_mode="hold";me.fit.lasers.clear();me.fit.pd=0.;
        auto threat=incoming(s.host.state(),me,other,18000.,2600.,mode==0?2:1);
        const auto wanted=threat.members.back().ship.id;
        b.packets.push_back(threat);
        const auto stock=me.stored(false);
        const string raw=R"({"ships":["B01"],"kind":"intercept","craft":"ray","count":1,"missile":)"+
            quote(wanted)+",\"contact_only\":"+flag(mode==2)+"}";
        if (mode==1) b.order(s.host,parse(R"({"ships":["B01"],"kind":"guard","craft":"ray"})"));
        else b.order(s.host,parse(raw));
        s.step(tick);
        expect(me.stats.interceptors==1 && me.stats.launched==1 && me.stored(false)==stock-1 &&
               me.target=="R01" && b.member("M1") && b.member(wanted),"missile defense failed on split");
        const auto untouched=b.status(s.host.state(),parse("{}"));
        const auto result=parse(b.predict_missile(s.host.state(),parse(
            "{\"missile\":\"M1\",\"horizon_s\":6,\"version\":"+num(b.version)+"}")));
        expect(result.at("path").array.size()>1 && result.at("times_s").array.size()==result.at("path").array.size() &&
               b.status(s.host.state(),parse("{}"))==untouched,"interceptor path mutated flight");
        std::cout<<"Intercept mode="<<mode<<" target="<<wanted<<" predicted="<<result.at("reason").string()
            <<" minimum="<<result.at("closest_m").numeric()<<" m\n";
        s.step(4.);
        expect(me.stats.missile_kills>=1 && !b.member(wanted) && !b.member("M1") &&
               me.hp==me.fit.hp && me.stats.interceptors==1 && me.stats.bursts==(mode==2?0u:1u),
               "missile missed a legitimate threat or double detonated");
        rejects([&]{b.order(s.host,parse(raw));});
    }
    auto& b=s.load();
    auto& me=b.ships.at("B01");
    auto& other=b.ships.at("R01");
    me.fire_mode="hold";me.fit.pd=0.;
    auto p=incoming(s.host.state(),me,other,250.,3200.);
    b.packets.push_back(p);
    auto order=parse(R"({"kind":"intercept","missile":"M900","ships":["B01"],"craft":"ray","count":1})");
    b.packets.front().blue=true;
    b.packets.front().members.front().ship.blue=true;
    rejects([&]{b.order(s.host,order);});
    b.packets.front()=p;
    auto stock=me.stored(false);
    b.order(s.host,order);
    s.step(.25);
    expect(me.stored(false)==stock && me.queued==0 && me.stats.launched==0,"lost target consumed a bay item");
}

void swarm(Session& s) {
    auto& b=s.load();
    auto& me=b.ships.at("B01");
    me.fire_mode="hold";
    me.defense="self";
    auto volley=parse(R"({"ships":["B01"],"kind":"missiles","craft":"ray","count":12,"contact_only":true})");
    b.order(s.host,volley);
    rejects([&]{b.order(s.host,volley);});
    s.step(.25);
    expect(b.packets.size()==1 && b.packets[0].compact() && b.missiles_in_flight()==12,"uncompressed launch");
    auto& group=b.packets.front();
    auto& lead=group.members[0].ship;
    expect(!lead.damage(2.,"drive") && lead.health.at("drive")==9.,"individual damage");
    for (const auto& [id,hp]:lead.fit.parts) {
        auto copy=lead;
        expect(copy.damage(hp,id) && !copy.alive(),"any destroyed missile part detonates");
    }
    auto trigger=s.host.state();
    auto saved=group;
    auto goal=index(trigger,"R01");
    trigger.rows[goal]=row(pos(group.motion)+unit(vel(group.motion))*15000.,{});
    b.expand(trigger);
    expect(b.packets.size()==12 && b.missiles_in_flight()==12,"terminal expansion");
    for (const auto& p:b.packets) {
        auto it=std::find_if(saved.members.begin(),saved.members.end(),[&](auto& m){return m.ship.id==p.id;});
        expect(it!=saved.members.end() && p.expanded && p.members.size()==1 &&
               p.members.front().ship.health==it->ship.health && p.mass==saved.mass &&
               pos(p.motion)==pos(saved.motion)+it->offset && vel(p.motion)==vel(saved.motion),
               "expansion discontinuity");
    }
    auto& live=s.load();
    live.order(s.host,volley);
    live.ships.at("B01").fire_mode="hold";
    live.ships.at("B01").defense="self";
    s.step(30.);
    expect(live.packets.size()==1 && live.packets.front().mass<88.,"powered pursuit");
    for (int k=121;k<=296 && live.packets.size()==1 && live.result.empty();++k) s.step(k*tick);
    const double split=s.host.time_s();
    std::cout<<"Split at "<<split<<" s tracks="<<live.packets.size()<<"\n";
    expect(live.packets.size()==12 && live.packets.front().phase=="terminal","terminal flight");
    auto mass=live.packets.front().mass;
    auto fuel_before=live.packets.front().members[0].ship.fit.fuel;
    orbit::Force acceleration;
    acceleration.body_id="R01";
    acceleration.start_s=split+tick;
    acceleration.vector={14.,0.,0.};
    acceleration.duration_s=3.;
    acceleration.acceleration=true;
    s.host.schedule_many({"test","maneuver"},{acceleration});
    s.step(split+5.);
    expect(!live.packets.empty() && live.packets.front().mass<mass && fuel_before==36.,"terminal correction after evasion");
    s.step(75.);
    auto hits=live.ships.at("B01").stats.hits;
    std::cout<<"Shared 12 -> terminal 12, moving target contacts "<<hits<<"\n";
    expect(hits>0 && live.ships.at("R01").hp<440.,"no Jolt missile impact");
}

void manual(Session& s) {
    auto& b=s.load();
    auto& ship=b.ships.at("B01");
    ship.fit.mounts[0].burst=1000000;
    ship.guns[0].rounds=2000000;
    const auto before=s.host.state();
    const auto dir=rotate(before.orientations_xyzw[index(before,"B01")],bow);
    auto cmd=parse(R"({"ships":["B01"],"kind":"guns","gun":"fore","mode":"bearing","direction":)"+xyz(dir)+"}");
    b.order(s.host,cmd);
    s.step(tick);
    const auto& firing=b.ships.at("B01");
    const auto next=s.host.state();
    const auto muzzle_state=muzzle(firing,firing.fit.mounts[0],next);
    expect(b.packets.size()==1 && b.packets[0].count==1000000. &&
        length(vel(b.packets[0].motion)-vel(muzzle_state)-dir*firing.fit.mounts[0].speed)<1.e-8,"fixed muzzle delta-v");
    cmd.object["direction"]=parse(xyz(dir*(-1.)));
    b.order(s.host,cmd);
    s.step(4.);
    expect(b.ships.at("B01").guns[0].state=="arc" && b.ships.at("B01").stats.fired==1000000,"fire through mount stop");
    // Let the live Jolt sweep stop a salvo at the surface and reconcile
    // both the individual gunner's and the overall report.
    auto& p=b.packets.at(0);
    const Vec3 start{earth_radius+200.,0.,0.},inward{-1.,0.,0.};
    p.motion=row(start,inward*7200.);
    p.spread=Spread::launch(row(start,{}),align(bow,inward),inward,7200.,{.001,.001,2.});
    s.step(4.+tick);
    const auto report=parse(b.status(s.host.state(),parse(R"({"detail":["B01"]})")));
    expect(b.packets.empty() && report.at("stats").at("blocked").numeric()==1 &&
           report.at("ships").array.at(0).at("stats").at("blocked").numeric()==1,
           "surface loss missing from battle report");
}

struct Play {
    Host host;
    std::shared_ptr<orbit::Application> app;
    Play(const std::filesystem::path& root,bool contacts=true) {
        orbit::WorldSpec defaults;
        defaults.contacts=contacts;
        app=orbit::load_application(root/"orbit_game",defaults,{});
    }
    Json run(const string& verb,const string& args="{}",bool paused=true) {
        auto r=app->request(host,verb,"{\"args\":"+args+"}",paused);
        if (!r.error.empty()) throw std::runtime_error(verb+" failed: "+r.error);
        expect(r.replaced==(verb=="load" || verb=="menu" || verb=="combat.deploy"),"unexpected catalog invalidation");
        return parse(r.json);
    }
    void reject(const string& verb,const string& args) {
        auto old=host.state();
        auto r=app->request(host,verb,"{\"args\":"+args+"}",true);
        expect(!r.error.empty() && !r.replaced && old.rows==host.state().rows &&
               old.mass_kg==host.state().mass_kg && old.revision==host.revision(),"partial application write");
    }
    Json status() {
        return run("combat.status",R"({"detail":["SC-01","SC-02","UAV-1-1"]})");
    }
    void step(double dt) {run("step","{\"duration_s\":"+num(dt)+"}");}
};
string start(bool all=false,bool enemy_active=false) {
    return "{\"protocol\":2,\"teams\":{},\"blue\":{\"class\":\"line\"},\"red\":{\"class\":\"line\"},"
        "\"all\":"+flag(all)+",\"enemy_active\":"+flag(enemy_active)+",\"auto_pause\":false,\"lead\":\"SC-01\",\"target\":\"SC-02\"}";
}
const string identity=R"({"body_id":"SC-01","generation":1})";
const string order=R"({"sortie":1,"ships":["SC-01"],"kind":"missiles","craft":"ray","count":12,"target":"SC-02","contact_only":true})";
const string fly=R"({"sortie":1,"ships":["SC-03"],"craft":"sparrow","count":2,"target":"SC-02","mission":"screen"})";
const string fleet=R"({"body_id":"SC-01","generation":1,"mode":"fleet","effective_s":2,"horizon_s":304})";

void flight(const std::filesystem::path& root) {
    Play p(root);
    expect(p.app->permits("app.query","","combat.order","")==false,"unsafe query");
    p.reject("combat.start",start());
    auto loaded=p.run("load",R"({"level":"stress-burn"})");
    expect(has(loaded,"combat_protocol") && loaded.at("count").numeric()==1000,"1000 ship extension unavailable");
    auto before=p.host.state();
    expect(p.status().at("active").kind=='f' && p.host.contacts_enabled(),"activated on load");
    auto plan=p.run("preview",fleet);
    const string commit="{\"confirmed\":true,\"token\":"+quote(plan.at("token").string())+"}";
    p.run("commit",commit);
    p.reject("commit",commit);
    p.step(3.);
    const auto running=p.host.state();
    const auto mass=running.mass_kg[index(running,"SC-01")];
    expect(mass<before.mass_kg[index(before,"SC-01")],"original fleet ignition");
    const auto t0=std::chrono::steady_clock::now();
    auto activated=p.run("combat.start",start(true,true));
    auto initial=p.status();
    expect(activated.at("participants").numeric()==1000 && p.host.state().rows==running.rows &&
           p.host.state().mass_kg==running.mass_kg && p.host.time_s()==3.,"start reset flight");
    expect(initial.at("rows").array.size()==1000 && initial.at("blue").numeric()==500 &&
           initial.at("red").numeric()==500 && initial.at("ships").array.size()==2,"wrong teams or unbounded details");
    p.reject("combat.order",R"({"sortie":1,"kind":"guns","ships":["SC-01","SC-02"],"mode":"hold"})");
    p.reject("combat.order",R"({"sortie":0,"kind":"guns","ships":["SC-01"],"mode":"hold"})");
    p.reject("orbit_only",R"({"enabled":true})");
    p.run("combat.order",order);
    p.reject("combat.order",order);
    p.step(.25);
    auto first=p.status();
    expect(first.at("missiles_in_flight").numeric()==12,"salvo from existing ship");
    const auto ship=p.run("status",identity);
    const auto old=p.host.state();
    p.reject("combat.deploy",R"({"sortie":1,"ships":["SC-03"],"craft":"sparrow","count":7,"target":"SC-02","mission":"screen"})");
    auto drones=p.run("combat.deploy",fly);
    auto now=p.host.state();
    const auto refresh=p.run("combat.status",R"({"sortie":1,"rows_since":1})");
    expect(refresh.at("rows_since").numeric()==0. && refresh.at("rows").array.size()==1002,
           "catalog changes require a complete roster");
    expect(drones.at("deployed").numeric()==2 && now.ids.size()==before.ids.size()+2 &&
           std::equal(old.rows.begin(),old.rows.end(),now.rows.begin()),"drone deployment replaced a ship");
    const auto retained=p.run("status",identity);
    expect(retained.at("plan_id").string()==ship.at("plan_id").string() &&
           retained.at("consumed_kg").numeric()==ship.at("consumed_kg").numeric(),"flight ledger changed after append");
    p.step(5.25);
    auto final=p.host.state();
    auto battle=p.status();
    int burning=0;
    for (std::size_t i=0;i<before.ids.size();++i) {
        if (p.host.fixed_mass(final.ids[i])) continue;
        expect(std::abs(before.mass_kg[i]-final.mass_kg[i]-12000.*6.5/(1200.*9.80665))<1e-6,
               "fuel accounting in battle");
        ++burning;
    }
    expect(burning==1000 && battle.at("rows").array.size()==1002 && battle.at("evaluations").numeric()>=1000,
           "full fleet not evaluated");
    expect(battle.at("stats").at("launched").numeric()>12 && final.mass_kg[index(final,"UAV-1-1")]<2010.,
           "enemy response or UAV motion missing");
    std::cout<<"stress-burn existing="<<burning<<", t="<<p.host.time_s()<<", orders="
        <<battle.at("evaluations").numeric()<<", participants=1002, launched="<<battle.at("stats").at("launched").numeric()
        <<", active trajectories="<<battle.at("packets").array.size()<<", wall_s="
        <<std::chrono::duration<double>(std::chrono::steady_clock::now()-t0).count()<<"\n";
    p.run("combat.end",R"({"sortie":1})");
    p.step(.5);
    expect(p.host.time_s()==9. && p.status().at("active").kind=='f' &&
        p.host.state().mass_kg[index(final,"SC-01")]<final.mass_kg[index(final,"SC-01")],"ending combat stopped the fleet");
    p.run("combat.start",start(true,false));
    auto restarted=p.status();
    expect(restarted.at("sortie").numeric()==2 && restarted.at("rows").array.size()==1002 &&
           restarted.at("packets").array.empty() && restarted.at("ships").array[2].at("drone").kind=='t' &&
           restarted.at("ships").array[2].at("capacity").numeric()==0,"released drone became a carrier");
    p.reject("combat.order",order);
    expect(p.host.time_s()==9. && p.run("status",identity).at("plan_id").string()==ship.at("plan_id").string(),
           "new exercise lost flight history");

    p.run("load",R"({"level":"stress"})");
    expect(p.status().at("active").kind=='f' && p.host.time_s()==0.,"reload contamination");
    const string members=R"("members":[{"id":"SC-01","generation":1},{"id":"SC-02","generation":1}])";
    const string form="{"+members+R"(,"effective_s":0.25,"duration_s":40,"slots_m":[[0,0,0],[0,0,900]],"rtn_m_s":[0,0,0]})";
    auto before_reform=p.host.state();
    const auto nearest=p.run("combat.nearby");
    expect(nearest.at("lead").string()=="SC-01" && nearest.at("target").string()=="SC-02" &&
           std::abs(nearest.at("distance_m").numeric()-200.)<.01,"closest existing pair");
    auto trial=p.run("stations.preview",form);
    expect(trial.at("slot_error_m").numeric()<3. && p.host.state().rows==before_reform.rows &&
           p.host.state().mass_kg==before_reform.mass_kg,"flight station preview");
    const string approval="{"+members+",\"confirmed\":true,\"token\":"+quote(trial.at("token").string())+"}";
    p.reject("stations.confirm","{"+members+",\"confirmed\":false,\"token\":"+quote(trial.at("token").string())+"}");
    p.run("stations.confirm",approval);
    p.reject("stations.confirm",approval);
    p.step(41.);
    auto moved=p.host.state();
    auto tracked=p.run("status",R"({"body_id":"SC-02","generation":1})");
    expect(std::abs(length(pos(at(moved,"SC-02"))-pos(at(moved,"SC-01")))-900.)<4. &&
           tracked.at("nodes").array.size()==2 &&
           std::abs(tracked.at("consumed_kg").numeric()-trial.at("ships").array[1].at("cost_kg").numeric())<1e-7,
           "formation did not reach normal flight ledger");
    const auto second=p.run("stations.preview","{"+members+R"(,"effective_s":42,"duration_s":10,"rtn_m_s":[0,0,2]})");
    p.step(.1);
    p.reject("stations.confirm","{"+members+",\"confirmed\":true,\"token\":"+quote(second.at("token").string())+"}");
    p.run("load",R"({"level":"stress"})");
    const auto total=p.host.state().ids.size();
    p.run("combat.start",start(true,false));
    const auto solution=p.run("combat.solve",R"({"sortie":1,"ship":"SC-01","target":"SC-02"})");
    expect(solution.at("valid").kind=='t' && solution.at("miss_m").numeric()<.25 && p.host.time_s()==0.,"Rail solution");
    p.run("combat.order",order);
    p.step(1.);
    auto settled=p.status();
    std::cout<<"stress participants="<<settled.at("rows").array.size()<<" Jolt hits="<<settled.at("stats").at("hits").numeric()
             <<" damage="<<settled.at("stats").at("damage").numeric()<<" miss="<<solution.at("miss_m").numeric()<<"\n";
    expect(settled.at("rows").array.size()==2000 && settled.at("stats").at("damage").numeric()>0 &&
           settled.at("stats").at("hits").numeric()>0 && p.host.state().ids.size()==total,"2000-ship damage");
    p.run("menu");
    expect(p.host.state().ids.empty(),"menu cleanup");
    p.run("load",R"({"level":"tutorial"})");
    p.run("combat.start",start());
    expect(p.status().at("rows").array.size()==2,"non-Rail native level");
    const auto moon_shot=p.run("combat.solve",R"({"sortie":1,"ship":"SC-01","target":"SC-02"})");
    expect(moon_shot.at("valid").kind=='t' && moon_shot.at("miss_m").numeric()<.25,"moon fire control");
    p.run("combat.order",R"({"sortie":1,"kind":"guns","ships":["SC-01"],"mode":"single"})");
    p.step(.25);
    expect(p.status().at("stats").at("damage").numeric()>0.,"lunar laser");
    p.run("load",R"({"level":"docking"})");
    p.reject("combat.start",start());
    Play no_jolt(root,false);
    no_jolt.run("load",R"({"level":"solar"})");
    no_jolt.reject("combat.start",start());
}
void endurance(const std::filesystem::path& root) {
    Play p(root);
    p.run("load",R"({"level":"stress-burn"})");
    const auto initial=p.host.state();
    const auto plan=p.run("preview",fleet);
    p.run("commit","{\"confirmed\":true,\"token\":"+quote(plan.at("token").string())+"}");
    auto init=start(true,true);
    init.pop_back();
    p.run("combat.start",init+",\"assist\":true}");
    auto begin=std::chrono::steady_clock::now();
    for (double t:{1.,10.,30.,60.,120.,180.,240.,304.}) {
        p.step(t-p.host.time_s());
        auto out=p.status();
        auto stats=out.at("stats");
        std::cout<<"flight t="<<p.host.time_s()<<" ships="<<out.at("rows").array.size()<<" shots="
            <<stats.at("rounds").numeric()<<" launched="<<stats.at("launched").numeric()
            <<" active="<<out.at("missiles_in_flight").numeric()<<" tracks="<<out.at("packets").array.size()
            <<" damage="<<stats.at("damage").numeric()<<" wall_s="
            <<std::chrono::duration<double>(std::chrono::steady_clock::now()-begin).count()<<std::endl;
        expect(out.at("rows").array.size()==1000 && p.host.time_s()==t,"fleet incomplete");
    }
    auto final=p.host.state();
    double consumed=0.;
    for (std::size_t i=0;i<initial.ids.size();++i) {
        if (p.host.fixed_mass(initial.ids[i])) continue;
        const auto diff=initial.mass_kg[i]-final.mass_kg[i];
        consumed+=diff;
        expect(std::abs(diff-12000.*300./(1200.*9.80665))<1e-7,"fuel divergence");
    }
    std::cout<<"fleet consumed="<<consumed<<std::endl;
    auto out=p.status();
    expect(out.at("missiles_in_flight").numeric()<=128,"automatic fire monopolized tracks");
    expect(p.host.events(0,"force.begin").size()==1000 && p.host.events(0,"force.end").size()==1000 &&
           out.at("stats").at("launched").numeric()>0 && out.at("stats").at("damage").numeric()>0,"incomplete engagement");
}
} // namespace
int main(int argc,char** argv) {
    try {
        if (argc==3 && string(argv[2])=="--overlap-benchmark") {
            benchmark_masks();
            return 0;
        }
        if (argc==3 && string(argv[2])=="--endurance") {
            endurance(argv[1]);
            return 0;
        }
        expect(argc==2,"mods path required");
        gaussian();
        expect(laser_rate(10.,10000.,10000.,2.)==2.5 && laser_rate(10.,10000.,10000.,2.5)==0. &&
               laser_rate(10.,5000.,10000.,2.)==5. && laser_rate(10.,15000.,10000.,2.)==0.,
               "continuous laser and full threshold gate");
        dispersion();
        samples();
        Session session(argv[1]);
        flight(argv[1]);
        salvos(session);
        overlap();
        tilted_masks();
        dense_overlap();
        crossfire(session);
        roster_delta(session);
        editor(session);
        lasers(session);
        manual(session);
        swarm(session);
        shell_geometry();
        warheads(session);
        defense_flight(session);
        std::cout<<"combat OK\n";
        return 0;
    } catch (const std::exception& e) {
        std::cerr<<"combat failure: "<<e.what()<<"\n";
        return 1;
    }
}
