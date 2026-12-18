void application(const char* program, const std::string& root) {
    Server server(program,root,false,root+"/orbit_game");
    Client c(server);
    check(c.authenticate(server).at("application").string()=="orbit_game","Missing application capability");
    const std::string load=R"(,"verb":"load","args":{"level":"ferry"})";
    c.ack(c.command("missing","app.command",load),false);
    const auto raw=c.command("first","app.command",R"(,"metadata_revision":1)"+load);
    c.ack(raw);
    c.init(12);
    c.state(12,false);
    const std::string status=R"(,"metadata_revision":2,"verb":"status","args":{"body_id":"SC-01","generation":1})";
    c.ack(c.command("query-1","app.query",status+R"(,"query_sequence":1)"),false);
    const auto delayed=c.command("query-2","app.query",status+R"(,"query_sequence":2,"wait_for_frame":true)");
    c.packet(delayed);
    c.credit(c.sequence);
    const auto read=c.json("command_ack");
    check(read.at("ok").kind=='t' && read.at("request_id").string()=="query-2" &&
          read.at("result").at("remaining_kg").numeric()==8000. && read.at("t").numeric()==0.,
          "Deferred flight query did not return the credited frame");
    c.ack(delayed,false);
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

    // Negotiated state controls have their own high-water mark. Even a
    // long tracking run must not consume the durable action receipts.
    for (int i=1;i<=4100;++i) {
        auto sequence=std::to_string(i);
        c.ack(c.command("control-"+sequence,"runtime_timing",epoch+
            ",\"control_sequence\":"+sequence+",\"paused\":true"));
        c.json("runtime_timing");
    }
    const auto stale=c.command("control-2","runtime_timing",epoch+R"(,"control_sequence":2,"paused":false)");
    check(c.ack(stale,false).at("error").string()=="stale_control","Re-executed a stale control");
    const auto commit=c.command("control-4101","app.command",epoch+
        R"(,"control_sequence":4101,"verb":"step","args":{"duration_s":1})");
    c.ack(commit,false);
    c.ack(c.command("fresh","app.command",epoch+R"(,"verb":"step","args":{"duration_s":1})"));
    c.state(12);
    check(c.header.at("t").numeric()==2.,"Unexpected step on control stream");
    for (int i=0;i<=4096;++i) {
        c.packet(c.command("fill-"+std::to_string(i),"runtime_timing",epoch+R"(,"paused":true)"));
        const auto ack=c.json("command_ack");
        if (ack.at("ok").kind=='f') {
            check(ack.at("error").string()=="request_limit" && i>4000,"Controls consumed durable receipts");
            break;
        }
        c.json("runtime_timing");
    }
    c.ack(c.command("exhausted","app.command",epoch+R"(,"verb":"step","args":{"duration_s":1})"),false);
    c.ack(c.command("control-4102","runtime_timing",epoch+R"(,"control_sequence":4102,"paused":false)"));
    c.json("runtime_timing");
    c.ack(c.command("emergency","runtime_timing",epoch+R"(,"paused":true)"));
    check(c.json("runtime_timing").at("paused").kind=='t',"Full receipts blocked pause");
}
