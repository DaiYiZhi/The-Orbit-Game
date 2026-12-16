// Optional real-scene check. The caller provides its own verified long Rail.
#include "plans.hpp"
#include "scenes.hpp"
#include <algorithm>
#include <cmath>
#include <iostream>
#include <iomanip>
#include <stdexcept>

int main(int argc,char** argv) {
    try {
        if (argc<6) throw std::invalid_argument(
            "Usage: test_journey ASSETS LEVEL TARGET DAYS ALTITUDE_M [--finite] [--flyby] "
            "[--fixed] [--auto] [--via ID] [--delay SECONDS] [--execute]");
        auto setup=orbit_game::Scenes(argv[1]).deploy(argv[2]);
        setup.spec.contacts=true;
        setup.spec.window_s=3600.;
        orbit_game::Journey path;
        path.target=argv[3];
        path.flight_s=std::stod(argv[4])*86400.;
        path.altitude_m=std::stod(argv[5]);
        path.departure_s=1.;
        path.background=setup.spec;
        path.assists.center=setup.primaries.count(path.target) && setup.primaries.at(path.target)==setup.scene.primary
            ? setup.scene.primary : setup.central_body;
        path.coverage_s=setup.scene.coverage_s;
        bool live=false;
        for (int i=6;i<argc;++i) {
            const std::string arg=argv[i];
            if (arg=="--finite") path.finite=true;
            else if (arg=="--flyby") path.capture=false;
            else if (arg=="--fixed") path.optimize=false;
            else if (arg=="--auto") path.auto_via=true;
            else if (arg=="--via" && i+1<argc) path.via.emplace_back(argv[++i]);
            else if (arg=="--delay" && i+1<argc) path.departure_s=std::stod(argv[++i]);
            else if (arg=="--execute") live=true;
            else throw std::invalid_argument("Unknown transfer option: "+arg);
        }
        orbit::Host host(setup.spec,setup.bodies);
        for (const auto& b:host.specification()) {
            auto it=setup.primaries.find(b.id);
            const auto& parent=it==setup.primaries.end()?setup.central_body:it->second;
            if (host.fixed_mass(b.id) && parent==path.assists.center) path.assists.bodies.push_back(b.id);
        }
        const auto& config=setup.ships.at(setup.pilot);
        const orbit_game::Craft ship{host.handle(setup.pilot),setup.primaries.at(setup.pilot),
                                     config.dry_kg,config.isp_s,config.thrust_n};
        orbit_game::Planner planner;
        const auto before=host.state();
        const auto plan=planner.journey(host,ship,path);
        if (host.state().rows!=before.rows || host.time_s()!=0. || !host.events().empty() ||
            plan.encounters.empty() || plan.encounters.back().id!=path.target ||
            (path.auto_via && plan.encounters.size()<2) || plan.nodes.empty())
            throw std::runtime_error("Invalid transfer review or nonisolated simulation");
        std::cout<<std::setprecision(13)<<"candidates="<<plan.candidates<<" elapsed_s="<<plan.elapsed_s
                 <<" delta_v_m_s="<<plan.delta_v_m_s<<" remaining_kg="<<plan.remaining_kg<<'\n';
        for (const auto& e:plan.encounters) {
            std::cout<<e.id<<" t="<<e.time_s<<" altitude_m="<<e.altitude_m
                     <<" speed_m_s="<<e.speed_m_s<<" turn_rad="<<e.turn_rad<<'\n';
            if (&e==&plan.encounters.back() ? std::abs(e.altitude_m-path.altitude_m)>500. :
                    e.altitude_m<path.assists.min_altitude_m)
                throw std::runtime_error("Encounter missed");
        }
        for (const auto& n:plan.nodes) {
            if (path.finite!=(n.duration_s>0.)) throw std::runtime_error("Unexpected thrust model");
            std::cout<<n.id<<" t="<<n.at_s<<" duration_s="<<n.duration_s<<'\n';
        }
        if (!live) return 0;
        planner.confirm(host,ship,plan.token,true);
        host.coast_to(plan.end_s);
        const auto final=host.state();
        const auto index=[&](const std::string& id) {
            return std::find(final.ids.begin(),final.ids.end(),id)-final.ids.begin();
        };
        const auto i=index(ship.body.id),j=index(path.target);
        const auto a=final.rows.at(i),b=final.rows.at(j);
        const auto radius=std::hypot(a[0]-b[0],a[1]-b[1],a[2]-b[2]);
        const auto target=host.specification().at(j);
        const double error=radius-target.radius_m-path.altitude_m;
        const double speed=std::hypot(a[3]-b[3],a[4]-b[4],a[5]-b[5]);
        std::cout<<"live_altitude_error_m="<<error<<" live_speed_m_s="<<speed<<'\n';
        if (std::abs(error)>500. || std::abs(final.mass_kg.at(i)-config.dry_kg-plan.remaining_kg)>1.e-7 ||
            (path.capture && std::abs(speed-std::sqrt(6.67430e-11*target.gravity_mass_kg/radius))>1.) ||
            final.time_s!=plan.end_s || !host.events(0,"contact.begin").empty())
            throw std::runtime_error("Live transfer disagrees with the review");
    } catch (const std::exception& error) {
        std::cerr<<"Transfer check failed: "<<error.what()<<'\n';
        return 1;
    }
}
