#pragma once

// OrbitGame's side of the flight-addon v1 contract. The SDK owns the loader
// and ABI. Only a fixed, trusted installation below this game's asset root
// is eligible. No executable path or internal verb is supplied by the client.
struct FlightAddon {
    std::shared_ptr<Application> module;
    bool running=false, interrupted=false, missiles=false;
    double epoch=0.;
    std::uint64_t tick=0;
    string fault;
    static constexpr double interval=.25;

    static bool reads(const string& verb) {
        return verb=="combat.catalog" || verb=="combat.status" || verb=="combat.nearby" ||
               verb=="combat.configure" || verb=="combat.solve" || verb=="combat.predict_missile";
    }
    static bool writes(const string& verb) {
        return verb=="combat.start" || verb=="combat.order" ||
               verb=="combat.end" || verb=="combat.deploy";
    }
    static string bindings(Host& host,const Deployment& d) {
        string json="{\"args\":{\"protocol\":2,\"missile_api\":1,\"end_s\":"+n(d.scene.end_s())+",\"ships\":{";
        bool first=true;
        for (const auto& [id,s]:d.ships) {
            if (!first) json+=',';
            first=false;
            json+=q(id)+":{\"primary\":"+q(d.primaries.at(id))+",\"name\":"+q(d.names.at(id))+
                ",\"generation\":"+n(host.handle(id).generation)+",\"auxiliary\":"+(s.auxiliary?"true":"false")+
                ",\"fuel_kg\":"+n(s.fuel_kg)+
                ",\"dry_kg\":"+n(s.dry_kg)+",\"isp_s\":"+n(s.isp_s)+",\"thrust_n\":"+n(s.thrust_n)+"}";
        }
        return json+"}}}";
    }
    void bind(const AppContext& context,Host& host,const Deployment& d) {
        if (d.ships.size()<2 || d.scene.contact_pair) return;
        const auto root=context.assets/"addons"/"orbit_combat";
        if (!std::filesystem::exists(root)) return;
        try {
            require(!std::filesystem::is_symlink(context.assets) && !std::filesystem::is_symlink(root.parent_path())
                && !std::filesystem::is_symlink(root) && !std::filesystem::is_symlink(root/"mod.json"));
            require(std::filesystem::file_size(root/"mod.json")<=65536);
            std::ifstream file(root/"mod.json",std::ios::binary);
            const string raw{std::istreambuf_iterator<char>(file),std::istreambuf_iterator<char>()};
            const auto manifest=JsonParser(raw).parse();
            require(manifest.at("application").string()=="orbit_game" && manifest.at("protocol").numeric()==2 &&
                    manifest.at("flight_addon").numeric()==1);
            auto instance=load_application(root,d.spec,context.controllers);
            const auto reply=instance->request(host,"flight.bind",bindings(host,d),true);
            require(reply.error.empty() && !reply.replaced);
            const auto caps=JsonParser(reply.json).parse();
            require(caps.at("flight_addon").numeric()==1 && caps.at("protocol").numeric()==2);
            if (manifest.object.count("missile_api") || caps.object.count("missile_api")) {
                require(manifest.at("missile_api").numeric()==1 && caps.at("missile_api").numeric()==1);
                missiles=true;
            }
            module=std::move(instance);
        } catch (...) {
            fault="战斗扩展不可用，请检查 OrbitCombat 2.x 安装与版本";
        }
    }
    bool manual(const string& id) const {
        return !module || !running || module->permits("flight.manual",{},"",id);
    }
    // Replaced replies are legal only for append-only forks. Old assignments,
    // planned burns, fuel and IDs must survive, with a fresh catalog revision.
    AppResult append(Host& host,Deployment& deployment,std::unique_ptr<Planner>& planner,
                     const string& raw) {
        Host candidate=Host::fork(host.checkpoint());
        auto reply=module->request(candidate,"deploy",raw,true);
        if (!reply.error.empty()) return reply;
        try {
            require(reply.replaced);
            auto next=deployment;
            const auto data=JsonParser(reply.json).parse();
            const auto& ids=data.at("ids");
            require(ids.kind=='a' && !ids.array.empty() && ids.array.size()<=64);
            auto specs=candidate.specification();
            const auto first=host.specification().size();
            require(specs.size()==first+ids.array.size());
            for (const auto& entry:ids.array) {
                const auto& id=entry.string();
                auto info=module->describe(id);
                auto tags=JsonParser(info.tags).parse();
                const string primary=tags.at("primary").string();
                require(candidate.fixed_mass(primary) && !candidate.fixed_mass(id));
                Ship s;
                s.auxiliary=true;
                s.id=tags.at("type").string();
                s.name=info.name;
                s.model=deployment.ships.at(deployment.pilot).model;
                s.dry_kg=tags.at("dry_kg").numeric();
                s.fuel_kg=tags.at("fuel_kg").numeric();
                s.thrust_n=tags.at("thrust_n").numeric();
                s.isp_s=tags.at("isp_s").numeric();
                s.radius_m=tags.at("radius_m").numeric();
                s.max_rate_deg_s.fill(tags.at("turn_deg_s").numeric());
                const auto& body=specs.at(first+next.ships.size()-deployment.ships.size());
                require(body.id==id && body.radius_m==s.radius_m && body.inertial_mass_kg==s.dry_kg+s.fuel_kg);
                s.fixed_pitch_inertia=body.inertia_kg_m2.value()[0];
                require(next.ships.emplace(id,s).second);
                next.names[id]=info.name;
                next.primaries[id]=primary;
            }
            auto migrated=planner->for_appended_catalog(host,candidate);
            require(module->request(candidate,"flight.accept","{\"args\":{}}",true).error.empty());
            host=std::move(candidate);
            deployment=std::move(next);
            planner=std::move(migrated);
            return reply;
        } catch (...) {
            module->request(host,"flight.reject","{\"args\":{}}",true);
            throw;
        }
    }
    AppResult call(Host& host,Deployment& scene,std::unique_ptr<Planner>& planner,
                   const string& verb,const string& raw,const Json& args,bool paused) {
        if (!module) return {{},fault.empty()?"当前飞行没有安装可用战斗扩展":fault};
        require(reads(verb) || writes(verb));
        if (interrupted && verb!="combat.end" && verb!="combat.status") return {{},fault};
        if (verb=="combat.start" && (scene.scene.orbit_only || !host.contacts_enabled()))
            return {{},"战斗需要 Jolt，请先开启实况碰撞检测"};
        if (verb=="combat.start") {
            const auto refresh=module->request(host,"flight.roster",bindings(host,scene),paused);
            if (!refresh.error.empty()) return refresh;
        }
        if (verb=="combat.deploy") {
            if (!paused) return {{},"暂停后可释放无人机"};
            if (!running) return {{},"请先开始战斗"};
            return append(host,scene,planner,raw);
        }
        if (verb=="combat.order" && args.at("kind").string()=="mission" &&
            args.at("mode").string()!="manual") {
            for (const auto& row:args.at("ships").array)
                if (planner->has_ledger(host.handle(row.string())))
                    return {{},"已有人工机动账本的无人机请继续使用手动飞行"};
        }
        auto reply=module->request(host,verb.substr(7),raw,paused);
        if (!reply.error.empty()) return reply;
        require(!reply.replaced);
        if (verb=="combat.start") {
            fault.clear();
            epoch=host.time_s();
            tick=0;
            running=true;
        } else if (verb=="combat.end") {
            running=false;
            interrupted=false;
            fault.clear();
        }
        if (verb=="combat.start" || verb=="combat.end" ||
            (verb=="combat.order" && args.at("kind").string()=="mission")) planner->invalidate();
        return reply;
    }

    // Split the existing flight advance only while a live engagement needs
    // observations. The caller still respects Planner cruise stops and Jolt.
    bool advance(Host& host,const Planner& planner,double window,double end,double seek) {
        const auto deadline=std::chrono::steady_clock::now()+std::chrono::milliseconds(60);
        while (host.time_s()<end) {
            const double next=epoch+double(tick+1)*interval;
            const auto cursor=host.coast_to(host.time_s()).last_sequence;
            const auto p=advance_flight(host,planner,window,std::min(next,end),0.);
            const bool boundary=p.time_s==next;
            auto reply=module->request(host,"flight.tick",
                "{\"args\":{\"after\":"+n(cursor)+",\"boundary\":"+(boundary?"true":"false")+"}}",false);
            if (!reply.error.empty() || reply.replaced) {
                running=false;
                interrupted=true;
                fault="战斗更新中断，已暂停并保留已提交的飞行时间";
                throw std::runtime_error("Flight addon failed");
            }
            if (boundary) ++tick;
            const auto update=JsonParser(reply.json).parse();
            if (update.at("complete").kind=='t') running=false;
            if (p.coverage_end || update.at("pause").kind=='t') return true;
            if (!running) {
                if (host.time_s()<end) advance_flight(host,planner,window,end,0.);
                return false;
            }
            if (seek>0. && std::chrono::steady_clock::now()>=deadline) break;
        }
        return false;
    }
};
