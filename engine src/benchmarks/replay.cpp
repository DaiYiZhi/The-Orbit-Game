// Standalone SDK consumer. Usage: orbit_replay fixture.json /path/to/JoltConsumer
// The original game's measured states and timings are never inputs to this process.
#include <orbit/engine.hpp>
#include "rail_metadata.h"

#include <algorithm>
#include <chrono>
#include <cmath>
#include <fstream>
#include <iomanip>
#include <iostream>
#include <limits>
#include <stdexcept>
#include <utility>

namespace {
using the_orbit_game_rail::Json;
using Clock = std::chrono::steady_clock;

Json read_fixture(const char* path) {
    std::ifstream input(path, std::ios::binary | std::ios::ate);
    const std::streamoff bytes = input.tellg();
    if (bytes <= 0 || bytes > 16 * 1024 * 1024)
        throw std::runtime_error("Expected a nonempty fixture up to 16 MiB");
    std::string text(static_cast<std::size_t>(bytes), '\0');
    if (!input.seekg(0).read(text.data(), static_cast<std::streamsize>(text.size())))
        throw std::runtime_error("Failed to read fixture");
    return the_orbit_game_rail::JsonParser(text).parse();
}

const std::vector<Json>& array(const Json& value) {
    if (value.kind != 'a') throw std::invalid_argument("Expected an array in the fixture");
    return value.array;
}

template<std::size_t N = 3>
std::array<double, N> vector_of(const Json& value) {
    const auto& values = array(value);
    if (values.size() != N) throw std::invalid_argument("Invalid vector dimension");
    std::array<double, N> result{};
    for (std::size_t i = 0; i < N; ++i) result[i] = values[i].numeric();
    return result;
}

int tick(const Json& value) {
    if (!value.integer || value.numeric() < 0 || value.numeric() > 6080)
        throw std::invalid_argument("Tick outside the 304 s benchmark");
    return static_cast<int>(value.number);
}

orbit::BodySpec body_spec(const Json& value) {
    orbit::BodySpec body;
    body.id = value.at("id").string();
    body.position_m = vector_of(value.at("position_m"));
    body.velocity_m_s = vector_of(value.at("velocity_m_s"));
    body.radius_m = value.at("radius_m").numeric();
    body.inertial_mass_kg = value.at("inertial_mass_kg").numeric();
    body.gravity_mass_kg = value.at("gravity_mass_kg").numeric();
    body.shape_center_m = vector_of(value.at("shape_center_m"));
    body.orientation_xyzw = vector_of<4>(value.at("orientation_xyzw"));
    for (const auto& s : array(value.at("mass_stages"))) {
        body.mass_stages.push_back({s.at("limit_kg").numeric(), s.at("base_kg").numeric(),
                                    vector_of(s.at("center_m")), vector_of(s.at("load_position_m")),
                                    vector_of<6>(s.at("inertia_kg_m2")), vector_of(s.at("specific_m2"))});
    }
    return body;
}

orbit::Force force_spec(const Json& value) {
    if (value.at("frame").string() != "RTN")
        throw std::invalid_argument("The fleet benchmark expects RTN vectors");
    orbit::Force force;
    force.body_id = value.at("body_id").string();
    force.start_s = value.at("start_s").numeric();
    force.duration_s = value.at("duration_s").numeric();
    force.frame = orbit::Frame::RTN;
    force.reference_body_id = value.at("reference_body_id").string();
    force.vector = vector_of(value.at("vector"));
    force.mass_kg = vector_of(value.at("mass_kg"));
    return force;
}

template<class Range>
void numbers(const Range& values) {
    std::cout << '[';
    bool first = true;
    for (const auto x : values) {
        if (!std::isfinite(x)) throw std::runtime_error("Non-finite replay output");
        if (!first) std::cout << ',';
        std::cout << x;
        first = false;
    }
    std::cout << ']';
}

void emit_frame(int n, const orbit::State& state, std::size_t dynamic_count) {
    std::cout << "{\"tick\":" << n << ",\"time_s\":" << state.time_s << ",\"rows\":[";
    for (std::size_t i = 0; i < state.rows.size(); ++i) {
        if (i) std::cout << ',';
        numbers(state.rows[i]);
    }
    std::cout << "],\"physical\":[";
    const auto first = state.ids.size() - dynamic_count;
    for (std::size_t i = first; i < state.ids.size(); ++i) {
        if (i != first) std::cout << ',';
        const auto& c = state.centers_m.at(i);
        const auto& q = state.orientations_xyzw.at(i);
        numbers(std::array<double, 8>{state.mass_kg.at(i), c[0], c[1], c[2], q[0], q[1], q[2], q[3]});
    }
    std::cout << "]}";
}

void pair_ids(const std::vector<std::string>& ids) {
    if (ids.size() != 2) throw std::runtime_error("Expected two contact participants");
    for (const auto& id : ids)
        if (std::any_of(id.begin(), id.end(), [](unsigned char x) { return x < 32; }))
            throw std::runtime_error("Invalid contact ID");
    std::cout << '[' << std::quoted(ids[0]) << ',' << std::quoted(ids[1]) << ']';
}

void replay(const Json& data, const char* jolt) {
    const auto& origin = data.at("origin");
    if (origin.at("kind").string() != "linear-v1")
        throw std::invalid_argument("Expected a linear inertial origin");
    orbit::WorldSpec spec;
    spec.mode = orbit::Mode::Rail;
    spec.rail_path = data.at("rail_path").string();
    spec.rail_sha256 = data.at("rail_sha256").string();
    spec.origin = orbit::Origin{origin.at("epoch_s").numeric(), vector_of(origin.at("position_ssb_m")),
                                vector_of(origin.at("velocity_ssb_m_s"))};
    spec.contacts = true;
    spec.jolt_executable = jolt;
    std::vector<orbit::BodySpec> bodies;
    std::vector<orbit::Input> inputs;
    std::vector<std::string> ids;
    for (const auto& b : array(data.at("bodies"))) bodies.push_back(body_spec(b));
    for (const auto& f : array(data.at("forces"))) inputs.emplace_back(force_spec(f));
    for (const auto& id : array(data.at("ordered_ids"))) ids.push_back(id.string());
    const auto dynamic_count = bodies.size();
    if (dynamic_count > 1000 || ids.size() > 1100 || dynamic_count > ids.size())
        throw std::invalid_argument("Unexpected benchmark roster dimensions");

    const auto start = tick(data.at("skip_ticks"));
    const auto end = tick(data.at("end_tick"));
    std::vector<int> probes;
    for (const auto& t : array(data.at("checkpoints"))) probes.push_back(tick(t));
    if (start >= end || probes.empty() || probes.size() > 64 || probes.front() != 0 ||
        probes.back() != end || !std::is_sorted(probes.begin(), probes.end()) ||
        std::adjacent_find(probes.begin(), probes.end()) != probes.end())
        throw std::invalid_argument("Invalid benchmark checkpoints");

    orbit::World world(std::move(spec), std::move(bodies));
    if (!inputs.empty()) world.schedule_many(inputs);
    std::vector<double> samples;
    std::vector<orbit::State> states;
    samples.reserve(end - start);
    states.reserve(probes.size());
    for (int n = 0; n <= end; ++n) {
        if (n) {
            const auto t = Clock::now();
            world.step_ticks(1);
            const auto elapsed = std::chrono::duration<double, std::milli>(Clock::now() - t);
            if (n > start) samples.push_back(elapsed.count());
        }
        if (world.time_s() != n / 20.) throw std::runtime_error("Unexpected simulation clock");
        if (states.size() < probes.size() && n == probes[states.size()]) {
            states.push_back(world.state());
            if (states.back().ids != ids || states.back().rows.size() != ids.size())
                throw std::runtime_error("Engine and fixture roster differ");
        }
    }

    // Verify the actual accepted inputs outside the measured loop. There
    // must be one start and one stop per participating object in a full run.
    const auto started=world.events(0, "force.begin");
    const auto stopped=world.events(0, "force.end");
    if (started.size()!=inputs.size() || stopped.size()!=(end>=302*20 ? inputs.size() : 0))
        throw std::runtime_error("Wrong number of accepted force boundaries");
    for (std::size_t i=0;i<started.size();++i) {
        const auto& force=std::get<orbit::Force>(inputs[i]);
        if (started[i].time_s!=force.start_s || started[i].bodies.at(0)!=force.body_id ||
            (!stopped.empty() && (stopped[i].time_s!=force.end_s() || stopped[i].bodies.at(0)!=force.body_id)))
            throw std::runtime_error("Force epochs or identities disagree with the initial program");
    }

    // Emit after the final tick. Preserve FP64 round trips, including signed zero.
    std::cout << std::showpoint << std::setprecision(std::numeric_limits<double>::max_digits10);
    std::cout << "{\"starts\":" << started.size() << ",\"stops\":" << stopped.size()
              << ",\"samples_ms\":";
    numbers(samples);
    std::cout << ",\"frames\":[";
    for (std::size_t i = 0; i < states.size(); ++i) {
        if (i) std::cout << ',';
        emit_frame(probes[i], states[i], dynamic_count);
    }
    std::cout << "],\"contacts\":[";
    bool first = true;
    for (const auto& event : world.events(0, "contact.begin")) {
        if (!first) std::cout << ',';
        std::cout << "{\"time_s\":" << event.time_s << ",\"bodies\":";
        pair_ids(event.bodies);
        std::cout << ",\"shapes\":";
        pair_ids(event.shapes);
        std::cout << '}';
        first = false;
    }
    std::cout << "]}\n";
}
} // namespace

int main(int argc, char** argv) {
    try {
        if (argc != 3) throw std::invalid_argument("Usage: orbit_replay fixture.json JoltConsumer");
        replay(read_fixture(argv[1]), argv[2]);
        return std::cout ? 0 : 1;
    } catch (const std::exception& e) {
        std::cerr << "Replay failed: " << e.what() << '\n';
        return 1;
    }
}
