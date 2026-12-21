// Exercise the real executable with a masked WebSocket client. No engine,
// host, or server code is linked into this test.
#include "rail_metadata.h"
#include <arpa/inet.h>
#include <fcntl.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <signal.h>
#include <sys/socket.h>
#include <sys/wait.h>
#include <unistd.h>

#include <algorithm>
#include <array>
#include <cerrno>
#include <cmath>
#include <cstring>
#include <iostream>
#include <stdexcept>
#include <string>
#include <vector>

namespace {
using the_orbit_game_rail::Json;
using the_orbit_game_rail::JsonParser;

void check(bool ok, const char* message) {
    if (!ok) throw std::runtime_error(message);
}

struct Descriptor {
    int fd;
    explicit Descriptor(int value) : fd(value) { check(fd >= 0, "Open test descriptor"); }
    Descriptor(const Descriptor&) = delete;
    Descriptor& operator=(const Descriptor&) = delete;
    ~Descriptor() { ::close(fd); }

    std::string read(std::size_t count) const {
        std::string bytes(count, '\0');
        std::size_t offset = 0;
        while (offset != count) {
            pollfd p{fd, POLLIN, 0};
            check(::poll(&p,1,5000) == 1, "Timed out awaiting server data");
            const auto got = ::read(fd, bytes.data()+offset, count-offset);
            check(got > 0, "Unexpected server disconnect");
            offset += got;
        }
        return bytes;
    }

    std::string until(const std::string& delimiter) const {
        std::string line;
        while (line.find(delimiter) == std::string::npos) {
            check(line.size() < 8192, "Unexpected server header length");
            line += read(1);
        }
        return line;
    }
};

struct Server {
    pid_t pid;
    int port = 0;
    std::string key;
    Server(const char* program, const std::string& root, bool all = false,const std::string& game = {}) {
        const auto sunlight = root+"/sunlight";
        const auto attitude = root+"/attitude";
        const auto propulsion = root+"/propulsion";
        int fds[2];
        check(::pipe2(fds, O_CLOEXEC) == 0, "Readiness pipe");
        Descriptor input(fds[0]), output(fds[1]);
        pid = ::fork();
        check(pid >= 0, "Fork server");
        if (!pid) {
            if (::dup2(output.fd, STDOUT_FILENO) < 0) _exit(126);
            if (root.empty()) ::execl(program, program, static_cast<char*>(nullptr));
            else if (!game.empty()) ::execl(program,program,"--application",game.c_str(),"--mod",sunlight.c_str(),
                                  "--mod",propulsion.c_str(),"--allow-disable",static_cast<char*>(nullptr));
            else if (all) ::execl(program, program, "--mod", sunlight.c_str(), "--mod", propulsion.c_str(),
                                  "--mod", attitude.c_str(), "--allow-disable", static_cast<char*>(nullptr));
            else ::execl(program, program, "--mod", sunlight.c_str(), static_cast<char*>(nullptr));
            _exit(127);
        }
        try {
            const auto ready = JsonParser(input.until("\n")).parse();
            port = static_cast<int>(ready.at("port").numeric());
            key = ready.at("key").string();
            check(port > 0 && port < 65536 && key.size() == 64 && ready.at("path").string() == "/flight",
                  "Invalid launch response");
        } catch (...) {
            terminate();
            throw;
        }
    }
    Server(const Server&) = delete;
    Server& operator=(const Server&) = delete;
    ~Server() { terminate(); }

    bool terminate() {
        if (pid <= 0) return true;
        const auto child = pid;
        pid = -1;
        int status = 0;
        ::kill(child,SIGTERM);
        for (int i=0; i<200; ++i) {
            const auto result = ::waitpid(child,&status,WNOHANG);
            if (result == child) return WIFEXITED(status) && WEXITSTATUS(status) == 0;
            if (result < 0 && errno != EINTR) return false;
            ::usleep(10000);
        }
        ::kill(child,SIGKILL);
        ::waitpid(child,&status,0);
        return false;
    }
};

struct Client {
    Descriptor socket{::socket(AF_INET, SOCK_STREAM | SOCK_CLOEXEC, 0)};
    std::string instance;
    std::uint32_t topology = 0;
    int sequence = 0, cursor = 0;
    Json header;
    std::vector<double> values;

    explicit Client(const Server& server) {
        sockaddr_in address{};
        address.sin_family = AF_INET;
        address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        address.sin_port = htons(server.port);
        check(::connect(socket.fd, reinterpret_cast<sockaddr*>(&address), sizeof(address)) == 0, "Loopback connect");
        const int on = 1;
        ::setsockopt(socket.fd, IPPROTO_TCP, TCP_NODELAY, &on, sizeof(on));
        send("GET /flight HTTP/1.1\r\nHost: 127.0.0.1:" + std::to_string(server.port) +
             "\r\nUpgrade: websocket\r\nConnection: keep-alive, Upgrade\r\nSec-WebSocket-Version: 13\r\n"
             "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n");
        const auto reply = socket.until("\r\n\r\n");
        check(reply.find("HTTP/1.1 101 ") == 0 &&
              reply.find("Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=") != std::string::npos,
              "WebSocket upgrade");
    }

    void send(const std::string& bytes) {
        std::size_t off = 0;
        while (off != bytes.size()) {
            const auto n = ::send(socket.fd, bytes.data()+off, bytes.size()-off, MSG_NOSIGNAL);
            check(n > 0, "Client write");
            off += n;
        }
    }

    void packet(std::string payload, unsigned opcode = 1, bool last = true) {
        std::string frame(1, static_cast<char>((last ? 128 : 0) | opcode));
        if (payload.size() < 126) frame += static_cast<char>(128 | payload.size());
        else {
            check(payload.size() <= 65535, "Test frame too large");
            frame += static_cast<char>(254);
            frame += static_cast<char>(payload.size() >> 8);
            frame += static_cast<char>(payload.size());
        }
        constexpr char mask[] = "Test";
        for (std::size_t i=0; i<payload.size(); ++i) payload[i] ^= mask[i%4];
        send(frame + mask + payload);
    }

    std::string message(int expected = 1) {
        const auto h = socket.read(2);
        check(static_cast<unsigned char>(h[0]) == 128+expected && (h[1] & 128) == 0,
              "Unexpected opcode, fragmentation, or mask");
        std::uint64_t size = h[1];
        if (size >= 126) {
            const auto ext = socket.read(size == 126 ? 2 : 8);
            size = 0;
            for (unsigned char c : ext) size = (size << 8) | c;
        }
        check(size <= 8*1024*1024, "Unbounded server frame");
        return socket.read(size);
    }

    void closed(unsigned code) {
        const auto bytes = message(8);
        check(bytes.size() == 2 && (std::uint8_t(bytes[0])*256u + std::uint8_t(bytes[1])) == code,
              "Wrong WebSocket close code");
    }

    Json json(const std::string& type) {
        auto record = JsonParser(message()).parse();
        check(record.at("type").string() == type, "Wrong message type");
        return record;
    }

    Json init(std::size_t count) {
        auto info = json("init");
        const auto& id = info.at("stream_instance_id").string();
        check(!id.empty() && (instance.empty() || instance == id), "Unexpected world identity");
        instance = id;
        check(info.at("metadata_revision").numeric() == ++topology &&
              info.at("bodies").array.size() == count, "Wrong topology");
        return info;
    }

    void state(std::size_t count, bool acknowledge = true) {
        const auto bytes = message(2);
        check(bytes.size() >= 24 && bytes.compare(0,8,"TOG_KIN1") == 0, "KIN1 magic");
        std::uint32_t fields[4];
        std::memcpy(fields,bytes.data()+8,sizeof(fields));
        check(fields[0] == topology && fields[1] == count && fields[2] <= bytes.size()-24 &&
              fields[3] == ((24u+fields[2]+7u)&~7u) && fields[3]+48*count == bytes.size(),
              "KIN1 frame prefix");
        header = JsonParser(bytes.substr(24,fields[2])).parse();
        check(header.at("stream_instance_id").string() == instance &&
              header.at("frame_sequence").numeric() == ++sequence && header.at("type").string() == "state" &&
              header.at("mass_kg").array.size() == count, "KIN1 metadata");
        values.resize(6*count);
        if (count) std::memcpy(values.data(),bytes.data()+fields[3],48*count);
        if (acknowledge) credit(sequence);
    }

    void credit(int n) {
        packet("{\"type\":\"kinematic_received\",\"stream_instance_id\":\"" + instance +
               "\",\"frame_sequence\":" + std::to_string(n) + "}");
    }

    Json authenticate(const Server& server, bool acknowledge = true) {
        packet("{\"auth\":\"",1,false);
        packet("pulse",9);
        check(message(10) == "pulse", "Ping during fragmented authentication");
        packet(server.key + "\"}",0);
        auto info = init(0);
        state(0,acknowledge);
        return info;
    }

    std::string command(std::string id, std::string name, std::string fields = {}) const {
        return "{\"type\":\"command\",\"stream_instance_id\":\"" + instance + "\",\"request_id\":\"" +
               id + "\",\"command\":\"" + name + "\"" + fields + "}";
    }

    Json ack(const std::string& raw, bool ok = true) {
        packet(raw);
        auto result = json("command_ack");
        check(result.at("ok").kind == (ok ? 't' : 'f') &&
              result.at("request_id").string() == JsonParser(raw).parse().at("request_id").string(),
              "Wrong command receipt");
        return result;
    }

    Json event(const std::string& expected = {}) {
        const auto packet = json("flight.event");
        const auto& item = packet.at("event");
        check(item.at("sequence").numeric() == ++cursor &&
              (expected.empty() || item.at("kind").string() == expected),
              "Wrong event sequence or kind");
        return item;
    }
};

void private_world(const char* program) {
    Server server(program, "");
    {
        Client c(server);
        check(c.authenticate(server,false).at("frame_wait").numeric()==1,"Missing credit option");
        const auto step=c.command("wait","clock.step",R"(,"ticks":1,"wait_for_frame":true)");
        c.packet(step);
        c.credit(0);
        const auto full=c.ack(c.command("other","clock.step",R"(,"ticks":1,"wait_for_frame":true)"),false);
        check(full.at("error").string()=="frame_pending" && full.at("t").numeric()==0.,"Incorrect waiting slot");
        check(c.ack(c.command("wait","clock.step",",\"ticks\":2"),false).at("error").string()=="request_conflict",
              "Conflicting request overwrote a deferred command");
        c.credit(c.sequence);
        const auto ok=c.json("command_ack");
        check(ok.at("request_id").string()=="wait" && ok.at("ok").kind=='t',"Deferred step lost");
        c.state(0,false);
        check(c.header.at("t").numeric()==.05,"Step executed more than once");
        const auto stale=c.command("old","clock.step",R"(,"ticks":1,"wait_for_frame":true,"basis_frame_sequence":1)");
        c.packet(stale);
        c.credit(c.sequence);
        check(c.json("command_ack").at("ok").kind=='f',"Deferred command skipped basis check");
        c.ack(step);
        c.ack(c.command("next","clock.step",",\"ticks\":1"));
        c.state(0,false);
        check(c.header.at("t").numeric()==.1,"Replay repeated step");
        c.packet(c.command("discard","clock.step",R"(,"ticks":1,"wait_for_frame":true)"));
    }
    {
        Client c(server);
        c.packet("{\"auth\":\"wrong\"}");
        c.closed(1008);
    }
    {
        Client c(server);
        c.send(std::string("\x81\xff\x00\x00\x00\x00\x00\x04\x00\x01",10));
        c.closed(1009); // 256 KiB + 1 byte, rejected before buffer allocation.
    }
    {
        Client c(server);
        c.send(std::string("\x81\x00",2));
        c.closed(1002); // An unmasked client frame is invalid.
    }
    std::string previous;
    {
        Client c(server);
        check(c.authenticate(server,false).at("mods").array.empty(), "Expected no installed mod");
        previous = c.instance;
        c.credit(0);
        c.ack(c.command("no-credit","clock.step",",\"ticks\":1"),false);
        c.credit(c.sequence);
        const auto spawn = c.command("a","body.spawn",
            R"(,"body":{"id":"probe","inertial_mass_kg":10,"radius_m":1,"velocity_m_s":[2,0,0],)"
            R"("orientation_xyzw":[0,0,0,1],"angular_velocity_rad_s":[0,0,1],"inertia_kg_m2":[4,4,4,0,0,0]})");
        const auto created = c.ack(spawn);
        check(created.at("body").at("generation").numeric() == 1, "Wrong initial generation");
        c.event("body.created");
        c.init(1);
        c.state(1);
        check(c.values.at(3) == 2., "Incorrect KIN1 velocity");
        const auto step = c.command("step","clock.step",",\"ticks\":2");
        c.packet(step);
        const auto original = c.message();
        check(JsonParser(original).parse().at("ok").kind == 't', "Step rejected");
        c.state(1);
        check(c.header.at("t").numeric() == .1 && std::abs(c.values.at(0)-.2) < 1.e-12,
              "Displacement or simulation clock");
        check(c.header.at("angular_velocity_rad_s").array.at(0).array.at(2).numeric() == 1. &&
              std::abs(c.header.at("orientation_xyzw").array.at(0).array.at(2).numeric()-std::sin(.05)) < 1.e-10,
              "Inertia or orientation missing from the physical state");
        c.packet(step);
        check(c.message() == original, "Replayed step did not return the identical receipt");
        c.ack(c.command("step","clock.step",",\"ticks\":3"),false);
        c.ack(c.command("stale","body.remove",R"(,"body":{"id":"probe","generation":2})"),false);
        c.ack(c.command("denied","mod.disable",R"(,"mod_id":"sunlight")"),false);
        c.ack(c.command("remove","body.remove",R"(,"body":{"id":"probe","generation":1})"));
        c.event("body.removed");
        c.init(0);
        c.state(0);
        check(c.header.at("t").numeric() == .1, "A duplicate request changed simulation time");
        c.ack(c.command("play","runtime_timing",",\"paused\":false"));
        c.json("runtime_timing");
        c.state(0,false);
        c.ack(c.command("pause","runtime_timing",",\"paused\":true"));
        check(c.json("runtime_timing").at("paused").kind == 't', "Clock did not pause without credit");
        // Disconnect without returning the pending credit.
    }
    {
        Client c(server);
        c.authenticate(server);
        check(c.instance != previous && c.header.at("t").numeric() == 0., "Shared stale world on reconnect");
        const auto current = c.instance;
        c.instance = previous;
        c.ack(c.command("stale","clock.step",",\"ticks\":1"),false);
        c.instance = current;
        c.packet("",8);
        c.closed(1000);
    }
    check(server.terminate(), "Server did not terminate cleanly");
}

void with_mod(const char* program, const std::string& root) {
    Server server(program, root);
    Client c(server);
    const auto info = c.authenticate(server);
    check(info.at("mods").array.at(0).string() == "sunlight", "Trusted package missing");
    const auto& commands = info.at("commands").array;
    check(std::any_of(commands.begin(), commands.end(),
                      [](const auto& cmd) { return cmd.string() == "sunlight.force"; }),
          "Missing advertised mod command");
    c.ack(c.command("spawn","body.spawn",R"(,"body":{"id":"probe","inertial_mass_kg":1})"));
    c.event("body.created");
    c.init(1);
    c.state(1);
    const std::string target = R"(,"body":{"id":"probe","generation":1},"mod_id":"sunlight")";
    c.ack(c.command("bad","mod.command",target+R"(,"verb":"unknown","args":[])"),false);
    const auto result = c.ack(c.command("ok","mod.command",target+R"(,"verb":"status","args":[])"));
    check(result.at("result").array.size() == 3, "Expected sunlight status fields");
    c.state(1);
    check(c.header.at("t").numeric()==0. && c.header.at("trajectory_break").kind=='f',
          "Status caused a motion discontinuity");
    c.ack(c.command("push","mod.command",target+R"(,"verb":"force","args":[1,0,0])"));
    c.state(1);
    c.ack(c.command("tick","clock.step",",\"ticks\":1"));
    const auto begin = c.event("force.begin");
    check(begin.at("channel").at("source").string() == "sunlight" &&
          begin.at("channel").at("name").string() == "pressure", "Force origin lost");
    c.state(1);
    check(std::abs(c.values.at(3)-.05) < 1.e-10, "Mod control missing from KIN1 state");
    check(!c.header.object.count("subscription"), "An unsubscribed connection received status data");
    check(server.terminate(), "Server did not terminate with a connected client");
}

void recover(const char* program, const std::string& root) {
    Server server(program,root);
    Client c(server);
    c.authenticate(server);
    c.ack(c.command("sun","body.spawn",R"(,"body":{"id":"sun"})"));
    c.event("body.created");
    c.init(1); c.state(1);
    c.ack(c.command("probe","body.spawn",R"(,"body":{"id":"probe","position_m":[1200,0,0]})"));
    c.event("body.created");
    c.init(2); c.state(2);
    const std::string target=R"(,"body":{"id":"probe","generation":1},"mod_id":"sunlight")";
    c.ack(c.command("setup","mod.command",target+R"(,"verb":"enable","args":[1,1e-17])"));
    c.state(2);
    c.ack(c.command("remove","body.remove",R"(,"body":{"id":"sun","generation":1})"));
    c.event("body.removed");
    c.init(1); c.state(1);
    c.ack(c.command("play","runtime_timing",",\"paused\":false"));
    c.json("runtime_timing");
    auto pause=c.json("runtime_timing");
    check(pause.at("paused").kind=='t' && pause.at("error").string()=="step_failed","Failed step was not paused");
    c.state(1);
    check(c.header.at("t").numeric()==0., "Lost committed time on error");
    c.ack(c.command("clear","mod.command",target+R"(,"verb":"disable","args":[])"));
    c.state(1);
    c.ack(c.command("retry","clock.step",",\"ticks\":1"));
    c.state(1);
    check(c.header.at("t").numeric()==.05,"Recovery after invalid control");
}

void subscriptions(const char* program, const std::string& root) {
    Server server(program,root,true);
    Client c(server);
    const auto info = c.authenticate(server);
    check(info.at("mods").array.size() == 3 && info.at("subscription").at("version").numeric() == 1,
          "Subscription capability missing");
    const std::string create = R"(,"body":{"id":"probe","inertial_mass_kg":1000,"inertia_kg_m2":[1,1,1,0,0,0]})";
    c.ack(c.command("create","body.spawn",create));
    c.event("body.created");
    c.init(1);
    c.state(1);
    const std::string body = R"("body":{"id":"probe","generation":1})";
    auto topic = [](const std::string& id, int gen = 1) {
        return R"({"topic":"mod.status","mod_id":")" + id + R"(","body":{"id":"probe","generation":)"
               + std::to_string(gen) + "}}";
    };
    const auto sun = topic("sunlight");
    const auto all = sun+","+topic("propulsion")+","+topic("attitude");
    const std::string fields = R"(,"version":1,"angular":false,"topics":[)";
    c.ack(c.command("version","subscribe",R"(,"version":2,"topics":[])"),false);
    c.ack(c.command("missing","subscribe",fields+topic("missing")+"]"),false);
    c.ack(c.command("duplicate","subscribe",fields+sun+","+sun+"]"),false);
    const auto sub = c.ack(c.command("subscribe","subscribe",fields+all+"]"));
    check(sub.at("topic_count").numeric() == 3, "Missing subscription receipt");
    c.state(1);
    check(c.header.at("subscription").at("topics").array.size() == 3 &&
          !c.header.object.count("angular_velocity_rad_s") && !c.header.object.count("orientation_xyzw") &&
          !c.header.object.count("angular_momentum_kg_m2_s"), "Status or angular field selection");
    // Removing a body revokes the subscription before that ID can be reused.
    c.ack(c.command("retire","body.remove",","+body));
    c.event("body.removed");
    c.init(0);
    c.state(0);
    check(!c.header.object.count("subscription"), "Retired handle remained subscribed");
    c.ack(c.command("restore","body.spawn",create));
    c.event("body.created");
    c.init(1);
    c.state(1);
    c.ack(c.command("stale","subscribe",fields+sun+"]"),false);
    const auto current = topic("sunlight",2)+","+topic("propulsion",2)+","+topic("attitude",2);
    c.ack(c.command("watch","subscribe",fields+current+"]"));
    c.state(1);
    c.ack(c.command("invalid","subscribe",R"(,"version":1,"topics":[{"topic":"mod.command","mod_id":"sunlight",)"
                    + body + "}]"),false);

    auto command = [&](const std::string& request, const std::string& id, const std::string& verb,
                       const std::string& args, bool ok = true) {
        const auto params = R"(,"body":{"id":"probe","generation":2},"mod_id":")" + id +
                            "\",\"verb\":\"" + verb + "\",\"args\":[" + args + "]";
        const auto reply = c.ack(c.command(request,"mod.command",params),ok);
        if (ok) c.state(1);
        return reply;
    };
    command("push","sunlight","force","0,100,0");
    command("turn","attitude","hold","0,0,1,0,1,1");
    const auto draft = command("preview","propulsion","preview","1000,0,0,100,900,1");
    const auto& result = draft.at("result").array;
    check(result.size() >= 2 && result[1].numeric() < 1000., "Missing projected final mass");
    const auto token = std::to_string(static_cast<std::uint64_t>(result[0].numeric()));
    command("declined","propulsion","confirm",token+",0",false);
    const auto& before = c.header.at("subscription").at("topics").array;
    check(before.at(1).at("result").array.at(0).numeric() == 0., "Preview armed live propulsion");
    command("confirm","propulsion","confirm",token+",1");
    command("expired","propulsion","confirm",token+",1",false);
    c.ack(c.command("advance","clock.step",",\"ticks\":1"));
    std::vector<std::string> sources;
    for (int i=0; i<3; ++i) {
        const auto e = c.event();
        const auto& source = e.at("channel").at("source").string();
        check(e.at("kind").string() == (source == "attitude" ? "torque.begin" : "force.begin"),
              "Incorrect input event");
        sources.push_back(source);
    }
    std::sort(sources.begin(),sources.end());
    check(sources == std::vector<std::string>{"attitude","propulsion","sunlight"}, "Missing control source");
    c.event("torque.end");
    c.state(1);
    const auto& readings = c.header.at("subscription").at("topics").array;
    check(readings.size() == 3 && c.values.at(3)>0. && c.values.at(4)>0. &&
          std::abs(c.header.at("mass_kg").array.at(0).numeric()-(1000.-.05*1000./980.665)) < 1.e-9,
          "Simultaneous force and mass programs");
    for (const auto& reading : readings) {
        const auto& values = reading.at("result").array;
        check(reading.at("ok").kind == 't' && reading.at("body").at("generation").numeric() == 2 &&
              values.at(0).numeric() == 1. && values.at(1).numeric() >= 1. && values.at(2).numeric() >= 1.,
              "Status does not refer to committed step");
    }
    c.ack(c.command("disable","mod.disable",R"(,"mod_id":"sunlight")"));
    c.event("input.revoked");
    c.init(1);
    c.state(1);
    check(c.header.at("subscription").at("topics").array.size() == 2, "Disabled mod remained subscribed");
    c.ack(c.command("clear","subscribe",R"(,"version":1,"topics":[])"));
    c.state(1);
    check(!c.header.object.count("subscription") &&
          c.header.at("angular_velocity_rad_s").array.at(0).array.at(2).numeric() > 0.,
          "Suppressing angular metadata must not suppress physics");
}
#ifdef ORBIT_TEST_APPLICATION
#include ORBIT_TEST_APPLICATION
#endif
} // namespace

int main(int argc, char** argv) {
    try {
        check(argc==3 || argc==4,"Expected server executable and package directory");
#ifdef ORBIT_TEST_APPLICATION
        if (argc==4) application(argv[1],argv[2]);
#else
        check(argc==3,"Unexpected application selector");
#endif
        private_world(argv[1]);
        with_mod(argv[1],argv[2]);
        recover(argv[1],argv[2]);
        subscriptions(argv[1],argv[2]);
    } catch (const std::exception& error) {
        std::cerr << "Protocol test failed: " << error.what() << '\n';
        return 1;
    }
}
