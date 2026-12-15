#include "../example.hpp"
#include "../../extensions/propulsion.hpp"

namespace {
using namespace example;

struct Program {
    Vec thrust{};
    double dry{}, rate{}, start{}, end{}, mass{};
    template<class Archive> void pack(Archive& a) {
        for (auto& x : thrust) a(x);
        a(dry);
        a(rate);
        a(start);
        a(end);
        a(mass);
    }
};

struct Propulsion {
    uint64_t enabled{}, token{}, revision{};
    Program draft, live;

    bool active(double t) const { return enabled && t < live.end; }
    template<class Archive> void pack(Archive& a) {
        a(token);
        a(revision);
        draft.pack(a);
        live.pack(a);
    }

    bool update(std::string_view verb, const OrbitModCommand& cmd, const OrbitModBody& body,
                OrbitModResult& result, uint64_t serial) {
        const auto& view = *cmd.view;
        if (verb == "stop" && !cmd.arg_count) {
            token = enabled = 0;
            return true;
        }
        if (verb == "preview" && cmd.arg_count == 6 && !body.fixed_mass) {
            const double* p = cmd.args;
            const double dry = p[4], duration = p[5];
            // The first confirmed model binds the inert mass of this generation.
            // Subsequent proposals cannot create usable mass by lowering it.
            if ((live.dry && dry != live.dry) || !(dry > 0 && dry <= body.mass_kg) ||
                serial == 0 || serial > (uint64_t{1} << 53)) return false;
            try {
                const double magnitude = std::hypot(p[0], p[1], p[2]);
                const orbit::propulsion::Burn burn{view.time_s, p[3], {p[0],p[1],p[2]},
                    {{0., magnitude}, {duration, magnitude}}};
                const orbit::propulsion::Plan plan(body.id, dry, body.mass_kg-dry, {burn});
                const auto& force = std::get<orbit::Force>(plan.inputs().front());
                const double rate = force.mass_kg->at(1);
                const double after = body.mass_kg + force.duration_s * rate;
                if (after < dry || !(after < body.mass_kg)) return false;
                draft = {force.vector, dry, rate, view.time_s, force.end_s(), body.mass_kg};
                token = serial;
                revision = view.revision;
                return output(result, {double(token), after});
            } catch (const std::invalid_argument&) {
                return false;
            }
        }
        if (verb == "confirm" && cmd.arg_count == 2 && token &&
            cmd.args[0] == double(token) && cmd.args[1] == 1. &&
            view.time_s == draft.start && view.revision == revision && body.mass_kg == draft.mass) {
            live = draft;
            token = 0;
            enabled = 1;
            return true;
        }
        return false;
    }

    bool step(Batch& batch, const OrbitModBody& body, const OrbitModWriter* writer) {
        const auto& view = batch.view;
        if (!active(view.time_s)) {
            enabled = 0;
            return true;
        }
        const double end = std::min(live.end, view.next_s);
        // The world owns mass. Re-read it at every accepted control boundary.
        const Vec mass{body.mass_kg, live.rate, 0.};
        if (body.mass_kg + (end-view.time_s)*live.rate < live.dry) return false;
        return emit(writer, body, "thrust", ORBIT_MOD_FORCE, view.time_s, end, live.thrust, &mass);
    }
};
} // namespace

extern "C" ORBIT_MOD_EXPORT const OrbitModApi* orbit_mod_get_api(uint32_t abi, uint32_t size) {
    return example::Instance<Propulsion>::api("propulsion", abi, size);
}

extern "C" ORBIT_MOD_EXPORT bool orbit_mod_passive_v1(const void* instance) {
    const auto& controls=static_cast<const example::Instance<Propulsion>*>(instance)->controllers;
    return std::none_of(controls.begin(),controls.end(),[](const auto& pair){return pair.second.enabled;});
}
