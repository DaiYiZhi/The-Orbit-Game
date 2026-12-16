void application(const char* program, const std::string& root) {
    Server server(program,root,false,root+"/orbit_game");
    Client c(server);
    check(c.authenticate(server).at("application").string()=="orbit_game","Missing application capability");
    const std::string load=R"(,"verb":"load","args":{"level":"ferry"})";
    c.ack(c.command("missing","app.command",load),false);
    const auto raw=c.command("first","app.command",R"(,"metadata_revision":1)"+load);
    c.ack(raw);
    c.init(12);
    c.state(12);
    const auto& tensors=c.header.at("inertia_kg_m2");
    check(tensors.object.size()==2 && tensors.at("SC-01").array.at(0).numeric()==120000. &&
          tensors.at("SC-02").array.at(0).numeric()==192000.,"Missing dynamic inertia telemetry");
    c.ack(raw); // exact retry must never replace the world again
    const auto old=c.command("old","app.command",R"(,"metadata_revision":2,"verb":"step","args":{"duration_s":1})");
    c.ack(c.command("second","app.command",R"(,"metadata_revision":2)"+load));
    c.init(12);
    c.state(12);
    c.ack(old,false);
    const std::string epoch=R"(,"metadata_revision":3)";
    c.ack(c.command("remove","body.remove",epoch+R"(,"body":{"id":"SC-01","generation":1})"),false);
    c.ack(c.command("disable","mod.disable",epoch+R"(,"mod_id":"sunlight")"),false);
    c.ack(c.command("foreign","mod.command",epoch+R"(,"body":{"id":"SC-01","generation":1},"mod_id":"propulsion","verb":"preview","args":[1,0,0,1200,4000,1])"),false);
    c.ack(c.command("current","app.command",epoch+R"(,"verb":"step","args":{"duration_s":1})"));
    c.state(12);
    check(c.header.at("t").numeric()==1.,"Stale request modified new world");
}
