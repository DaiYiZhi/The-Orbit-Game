// Private, single-writer sandbox. A connection owns its world. The first stdout
// line is a credential for the launching process, never a public health probe.
#include "websocket.hpp"
#include <orbit/application.hpp>
#include "rail_metadata.h"

#include <algorithm>
#include <charconv>
#include <cmath>
#include <cstring>
#include <iostream>
#include <limits>
#include <map>
#ifdef _WIN32
#include "sha256.hpp"
#else
#include <openssl/crypto.h>
#include <openssl/evp.h>
#endif
#include <stdexcept>

namespace {
using namespace std::chrono_literals;
using namespace orbit;
using local::Clock;
using the_orbit_game_rail::Json;
using the_orbit_game_rail::JsonParser;

constexpr char protocol[] = "orbit.sandbox.v1";
constexpr std::size_t max_commands = 4096;
constexpr std::size_t max_bodies = 4096;
constexpr std::size_t max_topics = 16;

struct Options {
    WorldSpec spec;
    std::filesystem::path application;
    std::vector<std::filesystem::path> mods;
    bool allow_disable = false;
};

void require(bool valid, const char* error) {
    if (!valid) throw std::invalid_argument(error);
}

Options options(int argc, std::filesystem::path::value_type** argv) {
    Options result;
    for (int i=1; i<argc; ++i) {
        const auto arg = std::filesystem::path(argv[i]).u8string();
        if (arg == "--mod" && i+1<argc) result.mods.emplace_back(argv[++i]);
        else if (arg=="--application" && i+1<argc && result.application.empty())
            result.application=argv[++i];
        else if (arg == "--jolt" && i+1<argc) {
            result.spec.contacts = true;
            result.spec.jolt_executable = argv[++i];
            require(!result.spec.jolt_executable.empty(), "Expected Jolt executable");
        } else if (arg == "--allow-disable") result.allow_disable = true;
        else throw std::invalid_argument("Usage: orbit_server [--application PACKAGE] [--mod PACKAGE]... [--jolt EXE] [--allow-disable]");
    }
    return result;
}

std::string quote(std::string_view value) {
    std::string s = "\"";
    for (unsigned char c : value) {
        if (c < 32) throw std::invalid_argument("Control character in identifier");
        if (c == '"' || c == '\\') s += '\\';
        s += static_cast<char>(c);
    }
    return s+'"';
}

std::string num(double x) {
    char buf[64];
    const auto r = std::to_chars(buf, buf+sizeof(buf), x, std::chars_format::general);
    require(std::isfinite(x) && r.ec == std::errc{}, "Invalid numeric output");
    return {buf, r.ptr};
}

template<class Range, class Encode> std::string list(const Range& range, Encode encode) {
    std::string s = "[";
    for (const auto& item : range) {
        if (s.size() != 1) s += ',';
        s += encode(item);
        if (s.size() > local::max_response) throw std::length_error("Output limit");
    }
    return s+']';
}

template<class Range> std::string numbers(const Range& values) { return list(values, num); }

const std::string& identifier(const Json& input) {
    const auto& s = input.string();
    require(!s.empty() && s.size() <= 128 &&
            std::none_of(s.begin(), s.end(), [](unsigned char c) { return c < 32; }), "Invalid ID");
    return s;
}

std::uint64_t integer(const Json& input) {
    const auto v = input.numeric();
    require(v >= 0 && v <= 9007199254740991. && std::floor(v) == v, "Invalid integer");
    return static_cast<std::uint64_t>(v);
}

template<std::size_t N> void read_vector(const Json& obj, const char* key, std::array<double,N>& out) {
    if (!obj.object.count(key)) return;
    const auto& data = obj.at(key);
    require(data.kind == 'a' && data.array.size() == N, "Incorrect array dimension");
    for (std::size_t j=0; j<N; ++j) out[j] = data.array[j].numeric();
}

BodySpec body_spec(const Json& obj) {
    BodySpec b;
    b.id = identifier(obj.at("id"));
    for (const auto& pair : obj.object) {
        const auto& name = pair.first;
        if (name == "radius_m") b.radius_m = pair.second.numeric();
        else if (name == "inertial_mass_kg") b.inertial_mass_kg = pair.second.numeric();
        else if (name == "gravity_mass_kg") b.gravity_mass_kg = pair.second.numeric();
        else if (name == "position_m") read_vector(obj, "position_m", b.position_m);
        else if (name == "velocity_m_s") read_vector(obj, "velocity_m_s", b.velocity_m_s);
        else if (name == "shape_center_m") read_vector(obj, "shape_center_m", b.shape_center_m);
        else if (name == "orientation_xyzw") read_vector(obj, "orientation_xyzw", b.orientation_xyzw);
        else if (name == "angular_velocity_rad_s") read_vector(obj, "angular_velocity_rad_s", b.angular_velocity_rad_s);
        else if (name == "inertia_kg_m2") read_vector(obj, "inertia_kg_m2", b.inertia_kg_m2.emplace());
        else require(name == "id", "Unsupported body property");
    }
    return b;
}

std::string fingerprint(std::string_view data) {
#ifdef _WIN32
    orbit::platform::Sha256 sha;
    sha.update(data.data(), data.size());
    return sha.finish();
#else
    std::array<unsigned char,EVP_MAX_MD_SIZE> sha{};
    unsigned n = 0;
    if (EVP_Digest(data.data(), data.size(), sha.data(), &n, EVP_sha256(), nullptr) != 1 || n != 32)
        throw std::runtime_error("Receipt digest unavailable");
    return {reinterpret_cast<const char*>(sha.data()), n};
#endif
}

bool authenticated(std::string_view auth, std::string_view key) {
    if (auth.size() != key.size()) return false;
#ifdef _WIN32
    volatile unsigned difference = 0;
    for (std::size_t i=0; i<key.size(); ++i)
        difference |= static_cast<unsigned char>(key[i] ^ auth[i]);
    return difference == 0;
#else
    return CRYPTO_memcmp(key.data(), auth.data(), key.size()) == 0;
#endif
}

struct Receipt { std::string hash, reply; };
struct AppError { std::string message; };
struct Topic { std::string mod; Handle handle; };

class Session {
    local::Socket& socket;
    const Options& config;
    const std::string instance = local::token();
    const std::string identity = ",\"stream_instance_id\":" + quote(instance);
    Host host;
    std::shared_ptr<Application> app;
    std::map<std::string,BodySpec> catalog;
    std::vector<std::size_t> staged_rotors;
    std::map<std::string,Receipt> receipts;
    std::vector<Topic> topics;
    bool angular = true;
    std::uint32_t topology = 1;
    std::uint64_t frame = 0, event_cursor = 0, published_events = 0;
    std::size_t receipt_bytes=0;
    bool pending = false, paused = true;
    double time_scale=1., until_s=0., work_s=.05;
    std::uint64_t query_sequence=0;
    bool seek_reports=false, unpublished=false;
    // A seek can publish several event batches before the next KIN1.
    bool trajectory_break=false;
    Clock::time_point next_snapshot{};
    std::uint64_t control_sequence=0;
    Receipt last_control;
    std::string deferred, deferred_id;
    Clock::time_point ack_by{}, next_tick{};

    std::string stamp() const {
        return identity + ",\"metadata_revision\":" + std::to_string(topology) +
               ",\"frame_sequence\":" + std::to_string(frame) + ",\"t\":" + num(host.time_s()) +
               ",\"context_revision\":" + std::to_string(host.revision()) +
               ",\"origin_revision\":0,\"motion_revision\":" + std::to_string(host.revision());
    }

    void init(const State& state) {
        std::size_t i = 0;
        staged_rotors.clear();
        const auto roster = list(state.ids, [&](const std::string& id) {
            const auto& spec = catalog.at(id);
            if (state.rotational[i] && !spec.mass_stages.empty()) staged_rotors.push_back(i);
            const auto info=app?app->describe(id):Presentation{id,"{\"dynamic\":true}"};
            return "{\"idx\":" + std::to_string(i++) + ",\"id\":" + quote(info.name) + ",\"body_id\":" + quote(id) +
                   ",\"generation\":" + std::to_string(host.handle(id).generation) +
                   ",\"r\":" + num(spec.radius_m) + ",\"m\":" + num(spec.gravity_mass_kg) +
                   ",\"tags\":"+info.tags+"}";
        });
        socket.text("{\"type\":\"init\"" + stamp() + ",\"protocol\":" + quote(protocol) +
                    ",\"application\":"+quote(config.application.filename().u8string())+
                    (dynamic_cast<QueryBlocks*>(app.get()) ? ",\"query_blocks\":1" : "")+
                    (app && app->permits("control.stream",{},{},{}) ? ",\"control_stream\":1" : "")+
                    ",\"mods\":" + list(host.mods(), quote) + ",\"commands\":" + list(host.commands(), quote) +
                    ",\"subscription\":{\"version\":1,\"topics\":[\"mod.status\"],\"max_topics\":" +
                    std::to_string(max_topics) + ",\"angular\":true}" +
                    ",\"position_scale\":1,\"G\":6.67430e-11,"
                    "\"units\":{\"position\":\"m\",\"velocity\":\"m/s\",\"mass\":\"kg\",\"time\":\"s\"},"
                    "\"kinematic_format\":\"the_orbit_game.kinematics.v1\",\"frame_credit\":1,\"seek_reports\":1,\"frame_wait\":1,"
                    "\"contacts\":" + (config.spec.contacts ? "true" : "false") +
                    ",\"can_disable_mod\":" + (config.allow_disable && !app ? "true" : "false") +
                    ",\"bodies\":" + roster + "}");
    }

    void timing(bool failed=false) {
        socket.text("{\"type\":\"runtime_timing\"" + stamp() + ",\"time_scale\":"+num(time_scale)+
                    ",\"until_s\":"+num(until_s)+",\"paused\":"+(paused ? "true" : "false")+
                    (failed ? ",\"error\":\"step_failed\"}" : "}"));
    }

    bool advance_clock() {
        // Adapt the work per publication, never the requested multiplier.
        // Slow integration must still leave the client opportunities to pause.
        const auto begin=host.time_s();
        const auto span=until_s>0. ? until_s-begin : time_scale/20.;
        const auto dt=std::min(span,work_s);
        const auto target=until_s>0. && dt==span ? until_s : begin+dt;
        require(std::isfinite(target) && target>begin,"Clock resolution exhausted");
        const auto start=Clock::now();
        bool finished;
        if (app && app->permits("clock.advance",{},{},{})) {
            const auto result=app->request(host,"clock.advance","{\"args\":{\"until_s\":"+num(target)+
                                           ",\"seek_s\":"+num(until_s)+"}}",false);
            require(result.error.empty() && !result.replaced,"Application clock failed");
            finished=JsonParser(result.json).parse().at("finished").kind=='t';
        } else {
            finished=(until_s==0. && time_scale==1. && dt==.05 ?
                      host.step_ticks(1) : host.coast_to(target)).coverage_end;
        }
        const double elapsed=std::chrono::duration<double>(Clock::now()-start).count();
        work_s=std::max(.05,(host.time_s()-begin)*std::clamp(.025/std::max(1.e-6,elapsed),.2,4.));
        return finished || (until_s>0. && host.time_s()>=until_s);
    }

    void events() {
        for (const auto& e : host.events(event_cursor)) {
            if (e.kind=="impulse") trajectory_break=true;
            auto s = "{\"type\":\"flight.event\"" + identity + ",\"event\":{\"sequence\":" +
                     std::to_string(++published_events) + ",\"time_s\":" + num(e.time_s) + ",\"kind\":" + quote(e.kind) +
                     ",\"bodies\":" + list(e.bodies, quote) + ",\"shapes\":" + list(e.shapes, quote);
            if (e.kind == "contact.begin") s += ",\"source\":\"Jolt\"";
            if (!e.channel.source.empty() || !e.channel.name.empty())
                s += ",\"channel\":{\"source\":" + quote(e.channel.source) +
                     ",\"name\":" + quote(e.channel.name) + "}";
            socket.text(s+"}}");
            event_cursor = e.sequence;
        }
        host.discard_events_through(event_cursor);
    }

    std::string readings() {
        // A topic always invokes the advertised status verb, never a caller-
        // supplied action. The values belong to the enclosing committed frame.
        return list(topics, [&](const Topic& t) {
            const auto id = "{\"topic\":\"mod.status\",\"mod_id\":" + quote(t.mod) +
                            ",\"body\":{\"id\":" + quote(t.handle.id) + ",\"generation\":" +
                            std::to_string(t.handle.generation) + "}";
            try {
                const auto result = host.command(t.mod, "status", t.handle);
                return id + ",\"ok\":true,\"result\":" + numbers(result) + "}";
            } catch (const std::exception&) {
                return id + ",\"ok\":false,\"error\":\"status_unavailable\"}";
            }
        });
    }

    void publish(bool new_catalog) {
        const auto state = host.state();
        if (new_catalog) init(state);
        const auto vectors = [](const auto& v) { return numbers(v); };
        auto header = "{\"type\":\"state\"" + stamp() + ",\"mass_kg\":" + numbers(state.mass_kg);
        header+=trajectory_break ? ",\"trajectory_break\":true" : ",\"trajectory_break\":false";
        if (app) header+=host.passive() ? ",\"controllers_active\":false" : ",\"controllers_active\":true";
        if (angular)
            header += ",\"orientation_xyzw\":" + list(state.orientations_xyzw, vectors) +
                      ",\"centers_m\":" + list(state.centers_m,vectors) +
                      ",\"angular_velocity_rad_s\":" + list(state.angular_velocity_rad_s, vectors) +
                      ",\"angular_momentum_kg_m2_s\":" + list(state.angular_momentum_kg_m2_s, vectors);
        if (angular && !staged_rotors.empty()) {
            header+=",\"inertia_kg_m2\":{";
            for (auto i:staged_rotors) {
                if (i!=staged_rotors.front()) header+=',';
                header+=quote(state.ids[i])+":"+numbers(state.inertia_kg_m2[i]);
            }
            header+='}';
        }
        if (!topics.empty()) header += ",\"subscription\":{\"version\":1,\"topics\":" + readings() + "}";
        header += '}';
        // KIN1: little-endian 24-byte prefix, JSON metadata, aligned rows of six doubles.
        static_assert(sizeof(Row) == 48 && std::numeric_limits<double>::is_iec559);
        const std::uint32_t offset = static_cast<std::uint32_t>((24+header.size()+7) & ~std::size_t(7));
        const std::uint32_t fields[] = {topology, static_cast<std::uint32_t>(state.rows.size()),
                                        static_cast<std::uint32_t>(header.size()), offset};
        std::string packet = "TOG_KIN1";
        packet.append(reinterpret_cast<const char*>(fields), sizeof(fields));
        packet += header;
        packet.resize(offset, '\0');
        if (!state.rows.empty()) packet.append(reinterpret_cast<const char*>(state.rows.data()), state.rows.size()*48);
        socket.binary(packet);
        trajectory_break=false;
        unpublished=false;
        next_snapshot=Clock::now()+400ms;
        pending = true;
        ack_by = Clock::now()+6s;
    }

    Handle handle(const Json& input) {
        const auto& target = input.at("body");
        const auto h = host.handle(identifier(target.at("id")));
        require(h.generation == integer(target.at("generation")), "Stale generation");
        return h;
    }

    std::string subscribe(const Json& input) {
        const auto& requests = input.at("topics");
        require(integer(input.at("version")) == 1 && requests.kind == 'a' &&
                requests.array.size() <= max_topics, "Invalid subscription");
        const auto flag = input.object.count("angular") ? input.at("angular").kind : 't';
        require(flag == 't' || flag == 'f', "Expected an angular flag");
        const auto commands = host.commands();
        std::vector<Topic> next;
        for (const auto& request : requests.array) {
            require(request.object.size() == 3 && request.at("topic").string() == "mod.status",
                    "Unsupported topic");
            const auto& id = identifier(request.at("mod_id"));
            require(std::find(commands.begin(), commands.end(), id+".status") != commands.end(),
                    "Unavailable status command");
            const auto target = handle(request);
            require(std::none_of(next.begin(), next.end(), [&](const auto& t) {
                return t.mod == id && t.handle.id == target.id;
            }), "Duplicate status topic");
            next.push_back({id, target});
        }
        topics.swap(next);
        angular = flag == 't';
        return ",\"version\":1,\"topic_count\":" + std::to_string(topics.size()) +
               ",\"angular\":" + (angular ? "true" : "false");
    }

    std::string apply(const std::string& name, const Json& input,const std::string& raw) {
        // Replacement worlds may reuse body IDs and generation numbers.
        if (app) require(input.object.count("metadata_revision"),"Missing topology revision");
        if (input.object.count("basis_frame_sequence"))
            require(integer(input.at("basis_frame_sequence")) == frame, "Stale frame");
        if (input.object.count("metadata_revision"))
            require(integer(input.at("metadata_revision")) == topology, "Stale topology");
        if (input.object.count("basis_context_revision"))
            require(integer(input.at("basis_context_revision")) == host.revision(), "Stale context");
        if (app && name!="app.command" && name!="subscribe" && name!="mod.command")
            require(app->permits(name,{},{},{}),"Application owns this command");
        if (name == "runtime_timing") {
            const bool set_pause=input.object.count("paused");
            const bool seek=input.object.count("until_s");
            require(set_pause || seek || input.object.count("time_scale"),"Empty clock command");
            const auto scale=input.object.count("time_scale") ? input.at("time_scale").numeric() : time_scale;
            require(std::isfinite(scale) && scale>0.,"Invalid scale");
            const auto flag=set_pause ? input.at("paused").kind : (paused ? 't' : 'f');
            require(flag=='t' || flag=='f',"Expected pause flag");
            double end=0.;
            if (seek) {
                end=input.at("until_s").numeric();
                require(paused && !pending && std::isfinite(end) && end>host.time_s(),"Invalid clock target");
            }
            seek_reports=seek && input.object.count("seek_reports") && integer(input.at("seek_reports"))==1;
            until_s=end;
            time_scale=scale;
            paused=!seek && flag=='t';
            work_s=.05;
            next_tick=Clock::now()+(seek ? 0ms : 50ms);
            return {};
        }
        require(!pending, "Acknowledge the previous frame");
        if (name == "subscribe") return subscribe(input);
        if (app && name=="app.command") {
            const auto& verb=identifier(input.at("verb"));
            require(verb!="clock.advance","Internal clock operation");
            auto result=app->request(host,verb,raw,paused);
            if (!result.error.empty()) throw AppError{std::move(result.error)};
            require(result.json.size()+1024<local::max_response,"Application response exceeds frame limit");
            if (result.replaced) {
                until_s=0.;
                time_scale=1.;
                work_s=.05;
                catalog.clear();
                for (const auto& spec:host.specification()) catalog.emplace(spec.id,spec);
                topics.clear();
                event_cursor=0;
                trajectory_break=false;
                ++topology;
            }
            return ",\"result\":"+result.json;
        }
        if (name == "body.spawn") {
            require(catalog.size() < max_bodies, "Body limit");
            auto body = body_spec(input.at("body"));
            body.epoch_s = host.time_s();
            const auto handles = host.spawn_many({body});
            catalog.emplace(body.id, body);
            ++topology;
            return ",\"body\":{\"id\":" + quote(body.id) + ",\"generation\":" +
                   std::to_string(handles.at(0).generation) + "}";
        }
        if (name == "body.remove") {
            const auto h = handle(input);
            host.remove_many({h});
            catalog.erase(h.id);
            topics.erase(std::remove_if(topics.begin(), topics.end(), [&](const auto& t) {
                return t.handle.id == h.id;
            }), topics.end());
            ++topology;
            return {};
        }
        if (name == "clock.step") {
            const auto ticks = integer(input.at("ticks"));
            require(paused && ticks >= 1 && ticks <= 200, "Expected 1-200 paused ticks");
            host.step_ticks(ticks);
            return {};
        }
        if (name == "mod.command") {
            const auto& params = input.at("args");
            require(params.kind == 'a' && params.array.size() <= 64, "Expected bounded numeric arguments");
            std::vector<double> args;
            for (const auto& arg : params.array) args.push_back(arg.numeric());
            const auto& id = identifier(input.at("mod_id"));
            const auto& verb = identifier(input.at("verb"));
            const auto h = handle(input);
            require(!app || app->permits(name,id,verb,h.id),"Disabled in this application");
            const auto result = host.command(id, verb, h, args);
            require(result.size() <= 256, "Mod result limit");
            return ",\"result\":" + numbers(result);
        }
        if (name == "mod.disable" && config.allow_disable) {
            const auto& id = identifier(input.at("mod_id"));
            host.disable(id);
            topics.erase(std::remove_if(topics.begin(), topics.end(), [&](const auto& t) {
                return t.mod == id;
            }), topics.end());
            ++topology;
            return {};
        }
        throw std::invalid_argument("Command not available");
    }

    void receive(const std::string& raw) {
        const auto input = JsonParser(raw).parse();
        const auto& type = input.at("type").string();
        if (type == "kinematic_received") {
            if (input.at("stream_instance_id").string() == instance && integer(input.at("frame_sequence")) == frame) {
                pending = false;
                if (!deferred.empty()) {
                    auto next=std::move(deferred);
                    deferred.clear();
                    deferred_id.clear();
                    receive(next);
                }
            }
            return;
        }
        require(type == "command", "Unexpected packet");
        const auto& request = identifier(input.at("request_id"));
        const auto& name = identifier(input.at("command"));
        const auto prefix = "{\"type\":\"command_ack\",\"request_id\":" + quote(request) +
                            ",\"command\":" + quote(name);
        auto reject = [&](const char* code) {
            socket.text(prefix + stamp() + ",\"ok\":false,\"error\":" + quote(code) + "}");
        };
        if (input.at("stream_instance_id").string() != instance) return reject("stale_session");
        // The next publication may overtake a request even if the client
        // already returned its previous credit. Defer only at explicit opt-in,
        // never bypass permission, sequence, receipt or basis validation.
        if (pending && !deferred_id.empty() && request==deferred_id)
            return reject(raw==deferred?"frame_pending":"request_conflict");
        if (pending && name!="runtime_timing" && !input.object.count("control_sequence") &&
            input.object.count("wait_for_frame") && input.at("wait_for_frame").kind=='t') {
            if (!deferred.empty()) return reject("frame_pending");
            deferred=raw;
            deferred_id=request;
            return;
        }
        // Read-only pages use a monotonic cursor, independent of the durable
        // action receipts. Never retain a fleet's entire trajectory in receipts.
        if (name=="app.query") {
            try {
                const auto seq=integer(input.at("query_sequence"));
                const auto& verb=identifier(input.at("verb"));
                require(app && !pending && seq>query_sequence && request=="query-"+std::to_string(seq) &&
                        integer(input.at("metadata_revision"))==topology &&
                        app->permits(name,{},verb,{}),"Invalid query");
                query_sequence=seq;
                std::string block;
                auto* source=dynamic_cast<QueryBlocks*>(app.get());
                const bool binary=source && input.object.count("accept_block") && input.at("accept_block").kind=='t';
                auto result=binary ? source->block_query(host,verb,raw,paused,block,&Host::sample_window) :
                                     app->request(host,verb,raw,paused);
                if (!result.error.empty()) return reject(result.error.c_str());
                require(!result.replaced,"Invalid query response");
                const auto head=prefix+stamp()+",\"ok\":true,\"result\":"+result.json+"}";
                if (block.empty()) {
                    require(head.size()<=local::max_response,"Invalid query response");
                    socket.text(head);
                } else {
                    const auto offset=(head.size()+23u)&~std::size_t{7};
                    require(offset+block.size()<=local::max_response,"Query block too large");
                    const std::uint32_t fields[]={static_cast<std::uint32_t>(head.size()),static_cast<std::uint32_t>(offset)};
                    std::string message("TOG_QRY1",8);
                    message.reserve(offset+block.size());
                    message.append(reinterpret_cast<const char*>(fields),sizeof(fields));
                    message+=head;
                    message.resize(offset,0);
                    message+=block;
                    socket.binary(message);
                }
            } catch (const std::exception&) { return reject("query_rejected"); }
            return;
        }
        if (request.rfind("query-",0)==0) return reject("request_conflict");
        const auto hash = fingerprint(raw);
        const bool control=input.object.count("control_sequence");
        if (control) {
            try {
                const auto seq=integer(input.at("control_sequence"));
                require(app && seq>0 && request=="control-"+std::to_string(seq) &&
                        integer(input.at("metadata_revision"))==topology &&
                        app->permits("control.stream",{},{},{}),"Unknown control stream");
                if (seq==control_sequence && hash==last_control.hash) return socket.text(last_control.reply);
                if (seq<=control_sequence) return reject("stale_control");
                if (name!="runtime_timing") {
                    require(name=="mod.command" && app->permits("control.setpoint",
                        identifier(input.at("mod_id")),identifier(input.at("verb")),handle(input).id),"Not a setpoint");
                    // A live frame can overtake a queued command. Keep one
                    // intent until that frame is acknowledged, without changing
                    // the world or taking control of the user's pause state.
                    if (pending) {
                        if (!deferred.empty()) return reject("control_pending");
                        deferred=raw;
                        return;
                    }
                }
                control_sequence=seq;
            } catch (const std::exception&) { return reject("control_rejected"); }
        } else if (request.rfind("control-",0)==0) return reject("request_conflict");
        if (auto found = receipts.find(request); found != receipts.end()) {
            if (found->second.hash != hash) return reject("request_conflict");
            return socket.text(found->second.reply);
        }
        // Never evict a receipt and then accidentally re-execute an old command.
        const bool pause_only=name=="runtime_timing" && input.object.count("paused") &&
            input.at("paused").kind=='t' && !input.object.count("until_s") && !input.object.count("time_scale");
        // Legacy clients with an exhausted journal can always stop the clock.
        const bool saturated=receipts.size()>=max_commands || receipt_bytes>=64u*1024u*1024u;
        if (!control && saturated && !pause_only) return reject("request_limit");
        const auto previous = topology;
        const auto time = host.time_s();
        bool ok = true;
        std::string extra;
        try {
            extra = apply(name, input,raw);
        } catch (const AppError& error) {
            extra=",\"error\":"+quote(error.message);
            ok=false;
        } catch (const std::exception&) {
            // Native errors can include local paths. Keep those off the wire.
            extra = ",\"error\":\"command_rejected\"";
            ok = false;
        }
        const bool changed = (ok && name != "runtime_timing") || time != host.time_s() ||
                             (unpublished && !seek_reports);
        if (changed) ++frame;
        const auto reply = prefix + stamp() + (ok ? ",\"ok\":true" : ",\"ok\":false") + extra + "}";
        if (control) last_control={hash,reply};
        else if (!saturated) {
            receipts.emplace(request, Receipt{hash, reply});
            receipt_bytes+=reply.size();
        }
        socket.text(reply);
        events();
        if (ok && name=="runtime_timing") timing();
        if (changed) publish(previous != topology);
    }

public:
    Session(local::Socket& socket, const Options& options)
        : socket(socket), config(options), host(options.spec) {
        host.load(config.mods);
        if (!config.application.empty())
            app=load_application(config.application,config.spec,config.mods);
    }

    void run() {
        frame = 1;
        publish(true);
        while (!local::stopping()) {
            const auto now = Clock::now();
            if (pending && now >= ack_by) return socket.close(1008);
            if (!pending && !paused && now >= next_tick) {
                try {
                    if (advance_clock()) {
                        paused=true;
                        until_s=0.;
                        timing();
                    }
                } catch (const std::exception&) {
                    // Retain the committed prefix and the session so the
                    // caller can revoke an invalid input and resume.
                    paused=true;
                    until_s=0.;
                    timing(true);
                }
                if (!paused && until_s>0. && seek_reports && Clock::now()<next_snapshot) {
                    // This is a progress hint, never a credited kinematic
                    // state. Check for pause between every application batch.
                    unpublished=true;
                    events();
                    socket.text("{\"type\":\"seek_progress\""+stamp()+",\"until_s\":"+num(until_s)+"}");
                    next_tick=Clock::now();
                    if (auto request=socket.receive(next_tick+1ms)) receive(*request);
                    continue;
                }
                ++frame;
                events();
                publish(false);
                // A stalled peer consumes no new simulation time or unbounded queue.
                next_tick = until_s>0. ? Clock::now() : std::max(next_tick+50ms, Clock::now());
                continue;
            }
            const auto deadline = pending ? ack_by : (paused ? now+60s : next_tick);
            if (auto request = socket.receive(deadline)) receive(*request);
        }
    }
};

void serve(local::Socket& client, const Options& config, const std::string& key) {
    client.upgrade();
    const auto deadline = Clock::now()+5s;
    while (Clock::now() < deadline) {
        const auto packet = client.receive(deadline);
        if (!packet) continue;
        const auto json = JsonParser(*packet).parse();
        const auto& auth = json.at("auth").string();
        if (!authenticated(auth, key) ||
            (json.object.count("protocol") && json.at("protocol").string() != protocol)) break;
        Session session(client, config);
        session.run();
        return;
    }
    client.close(1008);
}
} // namespace

#ifdef _WIN32
int wmain(int argc, wchar_t** argv) {
#else
int main(int argc, char** argv) {
#endif
    try {
        const std::uint32_t marker = 1;
        require(*reinterpret_cast<const unsigned char*>(&marker) == 1, "KIN1 requires little endian");
        const auto config = options(argc, argv);
        const auto key = local::token();
        local::Listener listener;
        std::cout << "{\"port\":" << listener.port() << ",\"path\":\"/flight\",\"protocol\":\""
                  << protocol << "\",\"key\":\"" << key << "\"}\n" << std::flush;
        while (!local::stopping()) {
            const auto fd = listener.accept();
            if (fd == local::invalid_socket) break;
            local::Socket socket(fd);
            try { serve(socket, config, key); }
            catch (const std::invalid_argument&) { socket.close(1007); }
            catch (const std::exception&) { socket.close(1011); }
        }
        return 0;
    } catch (const std::exception& error) {
        if (local::stopping()) return 0;
        std::cerr << "orbit_server: " << error.what() << '\n';
        return 1;
    }
}
