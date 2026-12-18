// Exercise the installed application package through its public boundary.
// The test deliberately does not link the game's scenes or planner sources.
#include <orbit/application.hpp>
#include "rail_metadata.h"

#include <algorithm>
#include <cmath>
#include <filesystem>
#include <iostream>
#include <stdexcept>
#include <thread>
#include <chrono>

namespace {
using namespace orbit;
using the_orbit_game_rail::Json;
using the_orbit_game_rail::JsonParser;
using Path = std::filesystem::path;

#define CHECK(x) do { if (!(x)) throw std::runtime_error(#x); } while (false)

struct Session {
    Host host;
    std::shared_ptr<Application> app;
    Session(const Path& root, WorldSpec defaults) : host(defaults) {
        const std::vector<Path> controllers{root/"sunlight", root/"attitude"};
        host.load(controllers);
        app=load_application(root/"orbit_game", defaults, controllers);
        CHECK(app);
    }

    AppResult invoke(const std::string& verb, const std::string& args, bool paused=true) {
        return app->request(host,verb,"{\"args\":"+args+"}",paused);
    }

    Json run(const std::string& verb, const std::string& args="{}") {
        const auto result=invoke(verb,args);
        if (!result.error.empty()) throw std::runtime_error(verb+" failed: "+result.error);
        CHECK(result.replaced==(verb=="load" || verb=="menu"));
        return JsonParser(result.json).parse();
    }

    void rejected(const std::string& verb, const std::string& args, bool paused=true) {
        const auto before=host.state();
        const auto result=invoke(verb,args,paused);
        CHECK(!result.error.empty() && !result.replaced);
        const auto after=host.state();
        CHECK(after.ids==before.ids && after.rows==before.rows && after.mass_kg==before.mass_kg);
        CHECK(after.orientations_xyzw==before.orientations_xyzw);
        CHECK(after.angular_velocity_rad_s==before.angular_velocity_rad_s);
        CHECK(after.revision==before.revision && after.time_s==before.time_s);
    }

    double mass(const std::string& id) const {
        const auto state=host.state();
        const auto it=std::find(state.ids.begin(),state.ids.end(),id);
        CHECK(it!=state.ids.end());
        return state.mass_kg.at(it-state.ids.begin());
    }
};

const std::string ferry=R"({"level":"ferry"})";
const std::string docking=R"({"level":"docking"})";
const std::string impulse=R"({"body_id":"SC-01","generation":1,"mode":"manual",)"
    R"("effective_s":1,"horizon_s":3,"nodes":[{"kind":"impulse","id":"M0001",)"
    R"("frame":"inertial","at_s":0,"duration_s":0,"vector":[0.1,0,0]}]})";

std::string confirmation(const Json& preview) {
    const auto& token=preview.at("token").string();
    CHECK(!token.empty() && token.find_first_not_of("0123456789abcdef")==std::string::npos);
    return "{\"confirmed\":true,\"token\":\""+token+"\"}";
}

void no_jolt(const Path& root) {
    Session s(root,WorldSpec{});
    s.run("load",ferry);
    CHECK(!s.host.contacts_enabled());
    s.rejected("preview",impulse);
    CHECK(s.host.events(0,"impulse").empty());
    const auto catalog=s.run("catalog");
    const auto& levels=catalog.at("levels").array;
    const auto disabled=std::find_if(levels.begin(),levels.end(),[](const Json& level){
        return level.at("id").string()=="docking";
    });
    CHECK(disabled!=levels.end() && disabled->at("available").kind=='f');
    CHECK(!disabled->at("reason").string().empty());
    s.rejected("load",docking);
    CHECK(s.mass("SC-01")==12000.);
}

void journey_scope(const Path& root) {
    WorldSpec defaults;
    defaults.contacts=true;
    Session s(root,defaults);
    s.run("load",ferry);
    // Fly the second ship after a previous maneuver. Leave a future burn
    // on the first ship and request its track, even for the isolated preview.
    auto prior=impulse;
    prior.replace(prior.find("SC-01"),5,"SC-02");
    const auto old=s.run("preview",prior);
    s.run("commit",confirmation(old));
    s.run("step",R"({"duration_s":2})");
    auto other=impulse;
    const std::string epoch="effective_s\":1";
    other.replace(other.find(epoch),epoch.size(),"effective_s\":3");
    const auto pending=s.run("preview",other);
    s.run("commit",confirmation(pending));
    const auto before=s.host.state();
    const auto journey=[](const std::string& id,const std::string& mode) {
        return "{\"body_id\":\""+id+R"(","generation":1,"mode":"journey","effective_s":4,)"
               R"("target_id":"moon","via":[],"flight_s":65000,"altitude_m":100000,"optimize":true,)"
               R"("watch":["SC-01"],"contact_mode":")"+mode+"\"}";
    };
    s.rejected("preview",journey("SC-01","surfaces"));
    const auto all=s.run("preview",journey("SC-02","all"));
    CHECK(all.at("omitted_ships").numeric()==0 && all.at("reference_states").object.count("SC-01"));
    const auto off=s.run("preview",journey("SC-02","off"));
    const auto solo=s.run("preview",journey("SC-02","surfaces"));
    for (const auto* draft:{&off,&solo}) {
        CHECK(draft->at("omitted_ships").numeric()==1);
        const auto& tracks=draft->at("reference_states").object;
        CHECK(!tracks.count("SC-01") && tracks.count("earth") && tracks.count("moon"));
        CHECK(draft->at("plan_id").string()==old.at("plan_id").string() && draft->at("revision").numeric()==2);
        CHECK(std::abs(draft->at("fuel_kg").numeric()+draft->at("mass_after_kg").numeric()-s.mass("SC-02"))<1.e-7);
        const auto& epochs=draft->at("times_s").array;
        CHECK(epochs.size()>70 && epochs.size()==tracks.at("moon").array.size());
        CHECK(epochs.size()==draft->at("tracks").array.back().at("states").array.size());
        CHECK(epochs.size()==draft->at("fuel_samples_kg").array.size());
        for (size_t i=1;i<epochs.size();++i) CHECK(epochs[i].numeric()>epochs[i-1].numeric());
        std::cout<<"Moon transfer samples "<<epochs.size()<<"\n";
    }
    CHECK(off.at("delta_v_m_s").numeric()==solo.at("delta_v_m_s").numeric());
    CHECK(s.host.time_s()==before.time_s && s.host.revision()==before.revision &&
          s.host.state().rows==before.rows && s.host.state().mass_kg==before.mass_kg);
    s.rejected("commit",confirmation(off));
    s.run("commit",confirmation(solo));
    const double end=solo.at("end_s").numeric();
    s.run("step","{\"duration_s\":"+std::to_string(end-before.time_s)+"}");
    CHECK(std::abs(s.mass("SC-01")-pending.at("mass_after_kg").numeric())<1.e-7);
    CHECK(std::abs(s.mass("SC-02")-solo.at("mass_after_kg").numeric())<1.e-7);
    CHECK(s.host.events(0,"impulse").size()==2+solo.at("nodes").array.size());
    const auto state=s.host.state();
    CHECK(state.ids==before.ids && state.ids.back()=="SC-02");
    const auto& final=solo.at("tracks").array.back().at("states").array.back().array;
    double error=0.;
    for (int i=0;i<3;++i) error=std::hypot(error,state.rows.back()[i]-final[i].numeric());
    CHECK(error<500.);
}

void docking_exercise(const Path& root) {
    WorldSpec defaults;
    defaults.contacts=true;
    Session s(root,defaults);
    const auto levels=s.run("catalog").at("levels").array;
    CHECK(std::any_of(levels.begin(),levels.end(),[](const Json& row){
        return row.at("id").string()=="docking" && row.at("available").kind=='t';
    }));
    const auto start=s.run("load",docking);
    CHECK(start.at("pilot").string()=="SC-01" && start.at("target").string()=="SC-02");
    CHECK(s.host.state().ids==std::vector<std::string>({"SC-01","SC-02"}));
    CHECK(!s.app->permits("runtime_timing","","",""));
    CHECK(!s.app->permits("clock.step","","",""));
    CHECK(!s.app->permits("mod.command","attitude","hold","SC-01"));
    const auto tags=JsonParser(s.app->describe("SC-01").tags).parse();
    CHECK(tags.at("port_id").string()=="port" && tags.at("port_radius_m").numeric()==.25);
    CHECK(tags.at("port_position_m").array.at(2).numeric()==-3.);
    const auto& initial=start.at("dock");
    CHECK(initial.at("locked").kind=='f' && initial.at("armed").kind=='f');
    CHECK(std::abs(initial.at("gap_m").numeric()-2.)<1.e-10);
    CHECK(initial.at("ports_m").array.size()==2 && initial.at("mass_kg").numeric()==2000.);
    const std::string arm=R"({"enabled":true})", release=R"({"confirmed":true})";
    const std::string advance=R"({"duration_s":3})";
    s.rejected("load",R"({"level":"docking","pilot_ship":"ferry"})");
    s.rejected("load",R"({"level":"docking","custom_ship":{}})");
    s.rejected("preview",impulse);
    s.rejected("dock.release",release);
    s.rejected("dock.arm",R"({"enabled":1})");
    s.rejected("dock.arm",arm,false);
    s.rejected("step",advance,false);
    s.rejected("step",R"({"duration_s":61})");

    // Explicitly withdraw authorization. Hulls remain separated when
    // the two offset interface spheres first meet at T + 10 s.
    CHECK(s.run("dock.arm",arm).at("dock").at("armed").kind=='t');
    CHECK(s.run("dock.arm",R"({"enabled":false})").at("dock").at("armed").kind=='f');
    const auto bounced=s.run("step",R"({"duration_s":12})").at("dock");
    CHECK(bounced.at("locked").kind=='f' && bounced.at("hits").array.size()==1);
    const auto& bounce=bounced.at("hits").array.front();
    CHECK(bounce.at("first").string()=="port" && bounce.at("second").string()=="port");
    CHECK(bounce.at("locked").kind=='f' && std::abs(bounce.at("time_s").numeric()-10.)<2.e-6);
    CHECK(std::abs(bounce.at("closing_m_s").numeric()-.2)<1.e-9);
    CHECK(std::abs(bounce.at("impulse_ns").numeric()-150.)<1.e-8);
    CHECK(std::abs(bounced.at("gap_m").numeric()-.2)<1.e-6);
    CHECK(std::abs(s.host.state().rows[0][3]+.05)<1.e-9 && s.host.time_s()==12.);
    s.rejected("dock.release",release);

    // Re-enter the same exercise, authorize near contact and reject an
    // invalid step. The next successful step must retain that authorization.
    s.run("load",docking);
    CHECK(s.run("step",R"({"duration_s":9})").at("dock").at("hits").array.empty());
    s.run("dock.arm",arm);
    const auto id=s.host.handle("SC-01").world;
    s.rejected("step",R"({"duration_s":0})");
    s.rejected("dock.release",release);
    CHECK(s.host.time_s()==9. && s.host.handle("SC-01").world==id);
    const auto captured=s.run("step",advance).at("dock");
    CHECK(captured.at("armed").kind=='f' && captured.at("locked").kind=='t');
    CHECK(captured.at("hits").array.size()==1 && captured.at("hits").array[0].at("locked").kind=='t');
    CHECK(std::abs(captured.at("hits").array[0].at("time_s").numeric()-10.)<2.e-6);
    CHECK(std::abs(captured.at("gap_m").numeric())<1.e-6);
    CHECK(s.host.time_s()==12. && s.mass("SC-01")==1000. && s.mass("SC-02")==1000.);
    s.rejected("dock.arm",arm);
    s.rejected("dock.release",R"({"confirmed":false})");
    s.rejected("dock.release",release,false);
    const auto held=s.run("step",advance).at("dock");
    CHECK(held.at("hits").array.empty() && held.at("locked").kind=='t');
    CHECK(std::abs(held.at("gap_m").numeric())<1.e-6 && s.host.time_s()==15.);
    const auto separated=s.run("dock.release",release).at("dock");
    CHECK(separated.at("locked").kind=='f' && separated.at("armed").kind=='f');
    CHECK(std::abs(s.host.state().rows[1][3]-s.host.state().rows[0][3]-.2)<1.e-9);
    s.rejected("dock.release",release);
    const auto drift=s.run("step",advance).at("dock");
    CHECK(drift.at("hits").array.empty() && std::abs(drift.at("gap_m").numeric()-.6)<1.e-6);
    s.run("menu");
    CHECK(s.host.state().ids.empty() && s.host.time_s()==0.);
    s.run("load",ferry);
    s.rejected("dock.arm",arm);
    CHECK(s.app->permits("clock.step","","",""));
}

void steering(const Path& root) {
    WorldSpec defaults;
    defaults.contacts=true;
    Session s(root,defaults);
    s.run("load",ferry);
    const auto initial=s.host.state();
    const auto first=initial.ids.size()-2;
    for (auto i:{first,first+1}) {
        const auto& id=initial.ids[i];
        const auto tags=JsonParser(s.app->describe(id).tags).parse();
        CHECK(initial.rotational[i] && tags.at("rotational").kind=='t');
        CHECK(tags.at("max_torque_nm").array[0].numeric()==20000.);
        CHECK(tags.at("max_rate_deg_s").array[2].numeric()==45.);
        const auto [x,y,z,w]=initial.orientations_xyzw[i];
        const double r=std::sqrt(.5);
        // Same 90-degree local pitch target on both ferries.
        s.host.command("attitude","hold",s.host.handle(id),{r*(x+w),r*(y+z),r*(z-y),r*(w-x)});
    }
    s.run("step",R"({"duration_s":0.05})");
    const auto turned=s.host.state();
    for (auto i:{first,first+1}) {
        const auto a=turned.angular_velocity_rad_s[i][0]/.05;
        CHECK(std::abs(a-20000./initial.inertia_kg_m2[i][0])<1.e-10);
    }
    const std::string burn=R"({"body_id":"SC-01","generation":1,"mode":"manual",)"
        R"("effective_s":0.25,"horizon_s":3,"nodes":[{"kind":"burn","id":"spin",)"
        R"("frame":"body","at_s":0,"duration_s":2,"vector":[0,0,-120000]}]})";
    const auto p=s.run("preview",burn);
    CHECK(s.host.state().orientations_xyzw==turned.orientations_xyzw && s.mass("SC-01")==12000.);
    CHECK(p.at("nodes").array.at(0).at("frame").string()=="body");
    s.run("commit",confirmation(p));
    auto trial=Host::fork(s.host.checkpoint());
    for (const auto& time:p.at("times_s").array) trial.advance_to(time.numeric());
    s.run("step",R"({"duration_s":3})");
    const auto live=s.host.state(), branch=trial.state();
    CHECK(live.inertia_kg_m2[first][0]<120000. && live.centers_m[first][2]<1.);
    CHECK(std::abs(live.mass_kg[first]-p.at("mass_after_kg").numeric())<1.e-8);
    const auto& last=p.at("tracks").array.back().at("states").array.back().array;
    for (int j=0;j<6;++j) CHECK(std::abs(live.rows[first][j]-last[j].numeric())<(j<3?.002:1.e-6));
    for (int j=0;j<4;++j)
        CHECK(std::abs(live.orientations_xyzw[first][j]-branch.orientations_xyzw[first][j])<1.e-9);
    for (int j=0;j<3;++j)
        CHECK(std::abs(live.angular_velocity_rad_s[first][j]-branch.angular_velocity_rad_s[first][j])<1.e-9);
}

Json wait_for_group(Session& s,const std::string& job) {
    for (int i=0;i<1500;++i) {
        auto status=s.run("search.poll","{\"mode\":\"journey\",\"search_id\":\""+job+"\"}");
        if (status.at("done").kind=='t') {
            CHECK(status.at("members").numeric()==status.at("completed").numeric());
            return s.run("formation.review","{\"search_id\":\""+job+"\"}");
        }
        std::this_thread::sleep_for(std::chrono::milliseconds(10));
    }
    throw std::runtime_error("Timed out waiting for formation");
}

void formation_transfer(const Path& root) {
    WorldSpec defaults;
    defaults.contacts=true;
    Session s(root,defaults);
    s.run("load",R"({"level":"solar"})");
    auto prior=impulse;
    prior.replace(prior.find("SC-01"),5,"SC-03");
    s.run("commit",confirmation(s.run("preview",prior)));
    const std::string args=R"({"body_id":"SC-03","generation":1,"mode":"journey","effective_s":2,)"
        R"("target_id":"moon","via":[],"flight_s":65000,"altitude_m":100000,"optimize":true,)"
        R"("background":true,"members":[{"id":"SC-03","generation":1},{"id":"SC-04","generation":1},)"
        R"({"id":"SC-05","generation":1}]})";
    auto duplicate=args;
    duplicate.replace(duplicate.find("SC-05"),5,"SC-04");
    s.rejected("preview",duplicate);
    auto stale=args;
    stale[stale.rfind(":1}")+1]='2';
    s.rejected("preview",stale);
    const auto before=s.host.state();
    const auto job=s.run("preview",args).at("search_id").string();
    const auto review=wait_for_group(s,job);
    const auto& rows=review.at("flights").array;
    CHECK(rows.size()==3 && !rows[0].at("reason").string().empty() && review.at("target").string()=="moon");
    std::vector<double> arrivals;
    for (size_t i=1;i<3;++i) {
        if (rows[i].object.count("reason")) throw std::runtime_error(rows[i].at("reason").string());
        arrivals.push_back(rows[i].at("arrival_s").numeric());
        CHECK(rows[i].at("fuel_kg").numeric()>0. && rows[i].at("remaining_kg").numeric()>0.);
        CHECK(std::abs(rows[i].at("altitude_m").numeric()-100000.)<500.);
        const auto detail=s.run("formation.detail","{\"search_id\":\""+job+"\",\"body_id\":\""+rows[i].at("body_id").string()+"\"}");
        CHECK(detail.at("nodes").array[0].at("at_s").numeric()==rows[i].at("departure_s").numeric());
    }
    CHECK(rows[1].at("delta_v_m_s").numeric()!=rows[2].at("delta_v_m_s").numeric());
    CHECK(before.rows==s.host.state().rows && before.mass_kg==s.host.state().mass_kg &&
          before.revision==s.host.revision() && s.host.time_s()==0.);
    const auto request="{\"search_id\":\""+job+"\",\"token\":\""+review.at("token").string()+"\",";
    s.rejected("formation.commit",request+R"("confirmed":false,"approved":["SC-04","SC-05"]})");
    s.rejected("formation.commit",request+R"("confirmed":true,"approved":["SC-03","SC-05"]})");
    s.rejected("formation.commit",request+R"("confirmed":true,"approved":["SC-04"]})");
    const auto accept=request+R"("confirmed":true,"approved":["SC-04","SC-05"]})";
    s.run("formation.commit",accept);
    s.rejected("formation.commit",accept);
    CHECK(s.host.time_s()==0. && before.mass_kg==s.host.state().mass_kg && s.host.revision()==before.revision+1);
    for (auto id:{"SC-03","SC-04","SC-05"})
        CHECK(s.run("status","{\"generation\":1,\"body_id\":\""+std::string(id)+"\"}").at("active").kind=='t');
    CHECK(s.run("status",R"({"generation":1,"body_id":"SC-01"})").at("nodes").array.empty());
    std::sort(arrivals.begin(),arrivals.end());
    for (const auto time:arrivals) {
        s.run("step","{\"duration_s\":"+std::to_string(time-s.host.time_s())+"}");
        const auto live=s.host.state();
        const auto index=[&](const std::string& id) {
            return std::size_t(std::find(live.ids.begin(),live.ids.end(),id)-live.ids.begin());
        };
        const auto moon=index("moon");
        for (const auto& row:rows) if (!row.object.count("reason") && row.at("arrival_s").numeric()==time) {
            const auto& ship=live.rows.at(index(row.at("body_id").string()));
            const auto& center=live.rows.at(moon);
            const double distance=std::hypot(ship[0]-center[0],ship[1]-center[1],ship[2]-center[2]);
            const double altitude=distance-s.host.specification().at(moon).radius_m;
            std::cout<<"Moon transfer "<<row.at("body_id").string()<<" t="<<time<<" altitude_m="<<altitude<<"\n";
            CHECK(std::abs(altitude-100000.)<500.);
        }
    }
    s.run("step",R"({"duration_s":0.01})");
    CHECK(s.mass("SC-01")==12000. && s.mass("SC-03")<12000.);
    for (size_t i=1;i<3;++i)
        CHECK(std::abs(12000.-s.mass(rows[i].at("body_id").string())-rows[i].at("fuel_kg").numeric())<1.e-7);

    s.run("load",ferry);
    const std::string pair=R"({"body_id":"SC-01","generation":1,"mode":"journey","effective_s":2,)"
        R"("target_id":"moon","via":[],"flight_s":65000,"altitude_m":100000,"optimize":true,)"
        R"("background":true,"contact_mode":"all","members":[{"id":"SC-01","generation":1},{"id":"SC-02","generation":1}])";
    const auto denied=s.run("preview",pair+R"(,"reserve_kg":20000})").at("search_id").string();
    const auto failed=wait_for_group(s,denied);
    CHECK(failed.at("token").string().empty() && failed.at("flights").array.size()==2);
    for (const auto& row:failed.at("flights").array) CHECK(!row.at("reason").string().empty());
    const auto interrupted=s.run("preview",pair+"}").at("search_id").string();
    const auto stop_args="{\"mode\":\"journey\",\"search_id\":\""+interrupted+"\"}";
    CHECK(s.run("search.stop",stop_args).at("stopped").kind=='t');
    s.rejected("formation.review",stop_args);
    CHECK(s.host.events().empty() && s.host.time_s()==0.);
    const auto full=s.run("preview",pair+"}").at("search_id").string();
    const auto checked=wait_for_group(s,full);
    CHECK(checked.at("contact_mode").string()=="all" && !checked.at("token").string().empty());
    CHECK(s.host.time_s()==0. && s.host.events().empty());
    s.run("step",R"({"duration_s":0.1})");
    s.rejected("formation.commit","{\"search_id\":\""+full+"\",\"token\":\""+checked.at("token").string()+
        R"(","confirmed":true,"approved":["SC-01","SC-02"]})");
}

void orbit_only(const Path& root) {
    WorldSpec defaults;
    defaults.contacts=true;
    Session s(root,defaults);
    CHECK(s.run("load",ferry).at("orbit_only").kind=='f');
    s.rejected("load",R"({"level":"docking","levels":{"docking":{"orbit_only":true}}})");
    s.rejected("load",R"({"level":"ferry","levels":{"ferry":{"orbit_only":1}}})");
    s.rejected("load",R"({"level":"stress","levels":{"stress":{"rail_threads":-1}}})");
    s.rejected("orbit_only",R"({"enabled":true})",false);
    const auto stale=s.run("preview",impulse);
    CHECK(s.run("orbit_only",R"({"enabled":true})").at("orbit_only").kind=='t');
    s.rejected("commit",confirmation(stale));
    const auto checked=s.run("preview",impulse);
    s.run("commit",confirmation(checked));
    s.run("step",R"({"duration_s":3})");
    CHECK(s.host.time_s()==3. && s.host.events(0,"impulse").size()==1);
    CHECK(s.mass("SC-01")==checked.at("mass_after_kg").numeric());
    CHECK(s.run("orbit_only",R"({"enabled":false})").at("orbit_only").kind=='f');
    CHECK(s.run("load",R"({"level":"ferry","levels":{"ferry":{"orbit_only":true}}})").at("orbit_only").kind=='t');
    s.run("load",docking);
    s.rejected("orbit_only",R"({"enabled":true})");
}

void fleet_clock(const Path& root) {
    WorldSpec defaults;
    defaults.contacts=true;
    Session s(root,defaults);
    for (const std::string level:{"stress-burn","stress"}) {
        const auto load="{\"level\":\""+level+"\"}";
        s.run("load",load);
        const auto start=s.host.state();
        CHECK(s.host.contacts_enabled() && s.host.passive());
        s.run("step",R"({"duration_s":3600})");
        const auto direct=s.host.state();
        s.run("load",load);
        CHECK(s.host.state().rows==start.rows);
        int frames=0;
        while (s.host.time_s()<3600.) {
            // Even a tiny realtime publication budget must not fragment a seek.
            const auto end=std::to_string(s.host.time_s()+.05);
            const auto result=s.invoke("clock.advance","{\"until_s\":"+end+",\"seek_s\":3600}",false);
            CHECK(result.error.empty() && ++frames<=2);
        }
        const auto seek=s.host.state();
        CHECK(seek.time_s==3600. && seek.rows==direct.rows && seek.mass_kg==direct.mass_kg);
        CHECK(seek.orientations_xyzw==direct.orientations_xyzw && s.host.events().empty());
    }
    s.run("load",ferry);
    s.host.command("attitude","hold",s.host.handle("SC-01"),{.6,0.,0.,.8});
    CHECK(!s.host.passive());
    CHECK(s.invoke("clock.advance",R"({"until_s":0.05,"seek_s":3600})",false).error.empty());
    CHECK(s.host.time_s()==.05);
}

void check_sketch(Session& s,const Json& reviewed) {
    CHECK(s.app->permits("app.query","","sketch",""));
    const auto before=s.host.state();
    const auto args=R"({"selected":"M0001","reference":"earth",)"+impulse.substr(1);
    s.rejected("sketch",args,false);
    const auto submit=[&](const std::string& input) {
        const auto job=s.run("sketch",input);
        CHECK(!job.object.count("token"));
        return "{\"serial\":"+std::to_string(static_cast<int>(job.at("serial").numeric()))+"}";
    };
    const auto wait=[&](const std::string& job) {
        for (int i=0;i<3000;++i) {
            auto result=s.run("sketch.poll",job);
            CHECK(!result.object.count("token"));
            if (result.at("ready").kind=='t') return result;
            std::this_thread::sleep_for(std::chrono::milliseconds(1));
        }
        throw std::runtime_error("Maneuver sketch timed out");
    };
    const auto first=submit(args);
    const auto latest=submit(args);
    s.rejected("sketch.poll",first);
    const auto result=wait(latest);
    CHECK(result.at("isolated").kind=='t');
    const auto& points=result.at("points").array;
    CHECK(points.size()==97 && points.front().array[0].numeric()==1. && points.back().array[0].numeric()==3.);
    bool compared=false;
    for (const auto& track:reviewed.at("tracks").array) {
        if (track.at("kind").string()!="draft") continue;
        const auto& end=track.at("states").array.back().array;
        CHECK(end.size()==6);
        for (int k=0;k<6;++k)
            CHECK(std::abs(end[k].numeric()-points.back().array[1].array[k].numeric())<.005);
        compared=true;
    }
    CHECK(compared);
    auto moving=args;
    moving.replace(moving.find("earth"),5,"SC-02");
    const auto pair=wait(submit(moving));
    CHECK(pair.at("isolated").kind=='f' && pair.at("points").array.size()==97);
    s.run("sketch.cancel");
    s.rejected("sketch.poll",latest);
    const auto after=s.host.state();
    CHECK(before.time_s==after.time_s && before.revision==after.revision && before.rows==after.rows);
    CHECK(before.mass_kg==after.mass_kg && before.orientations_xyzw==after.orientations_xyzw);
}

void application(const Path& root) {
    WorldSpec defaults;
    defaults.contacts=true;
    Session s(root,defaults);
    const auto catalog=s.run("catalog");
    CHECK(!catalog.at("levels").array.empty() && !catalog.at("ships").array.empty());
    CHECK(s.host.state().ids.empty());
    const auto loaded=s.run("load",ferry);
    CHECK(loaded.at("pilot").string()=="SC-01" && s.host.contacts_enabled());
    CHECK(s.host.mods().size()==2 && s.mass("SC-01")==12000. && s.mass("SC-02")==12000.);
    CHECK(!s.app->permits("body.remove","","","SC-01"));
    CHECK(!s.app->permits("mod.command","propulsion","confirm","SC-01"));
    CHECK(s.app->permits("mod.command","attitude","hold","SC-01"));
    const auto old_handle=s.host.handle("SC-01");
    // Display paths own separate horizons, with synchronous reference rows.
    CHECK(s.app->permits("app.query","","sky.paths",""));
    const auto sky=s.run("sky.paths",R"({"start_s":0,"references":["earth"],"paths":[)"
        R"({"id":"moon","horizon_s":43200,"intervals":768,"offset":0},)"
        R"({"id":"mars","horizon_s":999999,"intervals":384,"offset":0}]})");
    const auto& curves=sky.at("paths").array;
    CHECK(curves.size()==2 && curves[0].at("end_s").numeric()==43200.);
    CHECK(curves[1].at("end_s").numeric()==86400.);
    const auto& moon=curves[0].at("states").at("moon").array;
    const auto& earth=curves[0].at("states").at("earth").array;
    CHECK(moon.size()==769*7 && moon.size()==earth.size());
    for (size_t i=0;i<moon.size();i+=7) CHECK(moon[i].numeric()==earth[i].numeric());
    CHECK(curves[1].at("states").at("mars").array.size()==385*7);
    CHECK(s.host.time_s()==0. && s.host.handle("SC-01").world==old_handle.world);
    s.rejected("sky.paths",R"({"start_s":0,"references":[],"paths":[{"id":"moon","horizon_s":5,"intervals":0,"offset":0}]})");
    s.rejected("load",R"({"level":"ferry","pilot_ship":"flight","custom_ship":)"
                      R"({"dry_kg":-1,"fuel_kg":1500,"isp_s":400,"thrust_n":30000,"radius_m":3}})");
    CHECK(s.host.handle("SC-01").world==old_handle.world);
    s.rejected("preview",impulse,false);
    const auto forecast=s.run("forecast",R"({"body_id":"SC-01","generation":1,"horizon_s":3})");
    CHECK(!forecast.at("tracks").array.empty());
    const auto sparse=s.run("forecast",R"({"body_id":"SC-01","generation":1,"horizon_s":7200,"intervals":2,"paged":true})");
    const auto curved=s.run("forecast",R"({"body_id":"SC-01","generation":1,"horizon_s":7200,"intervals":2,"adaptive":true,"paged":true,"watch":["SC-02"]})");
    CHECK(sparse.at("times_s").array.size()==3 && curved.at("times_s").array.size()>24);
    CHECK(curved.at("times_s").array.size()==curved.at("reference_states").at("SC-02").array.size());
    CHECK(s.host.time_s()==0. && s.host.events().empty());
    const auto preview=s.run("preview",impulse);
    CHECK(preview.at("nodes").array.at(0).at("id").string()=="M0001");
    CHECK(preview.at("mass_after_kg").numeric()<12000. && !preview.at("tracks").array.empty());
    CHECK(s.host.time_s()==0. && s.mass("SC-01")==12000. && s.host.events(0,"impulse").empty());
    const auto old_commit=confirmation(preview);
    // The same level, body ID, generation, time and controller list receive
    // a fresh world identity. A credential cannot survive that transition.
    s.run("load",ferry);
    CHECK(s.host.handle("SC-01").world!=old_handle.world);
    s.rejected("commit",old_commit);
    const auto fresh=s.run("preview",impulse);
    // Display work must not disturb this separate, explicitly approved token.
    check_sketch(s,fresh);
    const auto commit=confirmation(fresh);
    s.rejected("commit","{\"confirmed\":false,\"token\":\""+fresh.at("token").string()+"\"}");
    const auto accepted=s.run("commit",commit);
    CHECK(accepted.at("revision").numeric()==1 && s.mass("SC-01")==12000.);
    CHECK(accepted.at("nodes").array.at(0).at("at_s").numeric()==1.);
    const auto future=s.run("forecast",R"({"body_id":"SC-01","generation":1,"horizon_s":3,"intervals":2,"paged":true})");
    CHECK(future.at("nodes").array.at(0).at("id").string()=="M0001" && s.host.time_s()==0.);
    CHECK(future.at("times_s").array.size()==4 && future.at("times_s").array[1].numeric()==1.);
    s.rejected("commit",commit);
    s.run("step",R"({"duration_s":2})");
    CHECK(s.host.time_s()==2. && s.host.events(0,"impulse").size()==1);
    CHECK(std::abs(s.mass("SC-01")-fresh.at("mass_after_kg").numeric())<1.e-8);
    const auto status=s.run("status",R"({"body_id":"SC-01","generation":1})");
    CHECK(status.at("active").kind=='f' && status.at("consumed_kg").numeric()>0.);
    CHECK(status.at("nodes").array.at(0).at("id").string()=="M0001");

    s.run("load",R"({"level":"ferry","pilot_ship":"flight","custom_ship":)"
                 R"({"dry_kg":3000,"fuel_kg":1500,"isp_s":400,"thrust_n":30000,"radius_m":3}})");
    CHECK(s.mass("SC-01")==4500. && s.mass("SC-02")==12000.);
    CHECK(s.host.time_s()==0. && s.host.events(0,"impulse").empty());
    auto fit=impulse;
    fit.replace(fit.find("manual"),6,"fit");
    const auto powered=s.run("preview",fit);
    CHECK(powered.at("tracks").array.size()==3 && powered.at("nodes").array.at(0).at("kind").string()=="burn");
    CHECK(powered.at("nodes").array.at(0).at("duration_s").numeric()>0.);
    s.run("commit",confirmation(powered));
    s.run("step",R"({"duration_s":2})");
    CHECK(s.host.events(0,"impulse").empty() && s.host.events(0,"force.end").size()==1);
    CHECK(std::abs(s.mass("SC-01")-powered.at("mass_after_kg").numeric())<1.e-8);

    // The solar deployment has a 30 m pair with two 14.5 m sphere hulls.
    // Ask for half a metre of surface clearance and zero relative velocity.
    const auto config=s.run("load",R"({"level":"solar"})").at("planning");
    CHECK(config.at("contact_mode").string()=="surfaces" && config.at("contact_modes").array.size()==3);
    CHECK(config.at("max_workers").numeric()>=config.at("auto_workers").numeric());
    CHECK(config.at("objectives").array.size()==4);
    const auto scan=s.run("preview",R"({"body_id":"SC-01","generation":1,"mode":"rendezvous",)"
        R"("effective_s":0.05,"target_id":"SC-02","clearance_m":0.5,"flight_s":20,"min_flight_s":1,)"
        R"("objective":"balanced","wait_s":4,"window_only":true,"background":true})");
    const auto key=scan.at("search_id").string();
    const auto args="{\"mode\":\"rendezvous\",\"search_id\":\""+key+"\"}";
    Json progress;
    for (int i=0;i<500;++i) {
        progress=s.run("search.poll",args);
        if (progress.at("done").kind=='t') break;
        std::this_thread::sleep_for(std::chrono::milliseconds(5));
    }
    const auto& grid=progress.at("window");
    CHECK(progress.at("done").kind=='t' && grid.at("cells").array.size()==289);
    CHECK(grid.at("best").at("shortest").numeric()>=0 && progress.at("choices").array.empty());
    CHECK(s.host.time_s()==0. && s.host.events().empty());
    s.rejected("search.cell","{\"search_id\":\""+key+"\",\"index\":16}");
    s.rejected("search.select","{\"search_id\":\""+key+"\",\"index\":0}");
    s.rejected("preview",R"({"body_id":"SC-01","generation":1,"mode":"rendezvous","contact_mode":"bad",)"
                             R"("effective_s":0.05,"target_id":"SC-02","clearance_m":0.5,"flight_s":20})");
    const auto arrival=s.run("preview",R"({"body_id":"SC-01","generation":1,"mode":"rendezvous",)"
                             R"("effective_s":0.05,"target_id":"SC-02","clearance_m":0.5,"flight_s":20})");
    CHECK(arrival.at("nodes").array.size()==2);
    CHECK(arrival.at("contact_mode").string()=="surfaces" && arrival.at("omitted_ships").numeric()==0);
    CHECK(s.host.time_s()==0. && s.host.events().empty());
    s.run("commit",confirmation(arrival));
    s.run("step",R"({"duration_s":20.05})");
    const auto state=s.host.state();
    const auto row=[&](const std::string& id) {
        return state.rows.at(std::find(state.ids.begin(),state.ids.end(),id)-state.ids.begin());
    };
    const auto a=row("SC-01"), b=row("SC-02");
    CHECK(std::abs(std::hypot(a[0]-b[0],a[1]-b[1],a[2]-b[2])-29.5)<.05);
    CHECK(std::hypot(a[3]-b[3],a[4]-b[4],a[5]-b[5])<.001);
    CHECK(s.host.events(0,"impulse").size()==2 && s.host.events(0,"contact.begin").empty());
    s.run("menu");
    CHECK(s.host.state().ids.empty() && s.host.time_s()==0.);
}
} // namespace

int main(int argc,char** argv) {
    try {
        CHECK(argc==2);
        const auto root=std::filesystem::u8path(argv[1]);
        no_jolt(root);
        journey_scope(root);
        docking_exercise(root);
        steering(root);
        formation_transfer(root);
        fleet_clock(root);
        orbit_only(root);
        application(root);
    } catch (const std::exception& error) {
        std::cerr<<"Orbit application test failed: "<<error.what()<<'\n';
        return 1;
    }
}
