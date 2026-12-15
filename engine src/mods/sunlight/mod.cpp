#include "../example.hpp"

namespace {
using namespace example;

struct Sunlight {
    uint64_t enabled{}, fixed{}, sun_generation{};
    double area_m2{}, pressure_pa{};
    Vec force{};
    bool active(double) const { return enabled != 0; }

    template<class Archive> void pack(Archive& a) {
        a(fixed);
        a(sun_generation);
        a(area_m2);
        a(pressure_pa);
        for (auto& x : force) a(x);
    }

    bool update(std::string_view verb, const OrbitModCommand& cmd, const OrbitModBody&,
                OrbitModResult&, uint64_t) {
        if (verb == "disable" && !cmd.arg_count) {
            enabled = 0;
            return true;
        }
        if (verb == "force" && cmd.arg_count == 3) {
            std::copy_n(cmd.args, 3, force.begin());
            enabled = fixed = 1;
            return true;
        }
        if (verb != "enable" || cmd.arg_count != 2 || cmd.args[0] <= 0 || cmd.args[1] <= 0 ||
            !std::strcmp(cmd.body_id, "sun")) return false;
        const auto* sun = find(*cmd.view, "sun");
        if (!sun) return false;
        sun_generation = sun->generation;
        area_m2 = cmd.args[0];
        pressure_pa = cmd.args[1];
        fixed = 0;
        enabled = 1;
        return true;
    }

    bool step(Batch& batch, const OrbitModBody& body, const OrbitModWriter* writer) {
        const auto& view = batch.view;
        Vec v = force;
        if (!fixed) {
            // Constant projected area, isotropic source, no eclipses. Recompute
            // once per simulated control period and hold until the next one.
            constexpr double au_m = 149597870700.;
            const auto* sun = batch.source("sun");
            if (!sun || sun->generation != sun_generation) return false;
            for (int j = 0; j < 3; ++j) v[j] = body.row[j] - sun->row[j];
            const double r = std::hypot(v[0], v[1], v[2]);
            if (!(r > 0 && std::isfinite(r))) return false;
            const double magnitude = area_m2 * pressure_pa * (au_m/r) * (au_m/r);
            for (auto& x : v) x = x / r * magnitude;
        }
        return emit(writer, body, "pressure", ORBIT_MOD_FORCE, view.time_s, view.next_s, v);
    }
};
} // namespace

extern "C" ORBIT_MOD_EXPORT const OrbitModApi* orbit_mod_get_api(uint32_t abi, uint32_t size) {
    return example::Instance<Sunlight>::api("sunlight", abi, size);
}

extern "C" ORBIT_MOD_EXPORT bool orbit_mod_passive_v1(const void* instance) {
    const auto& controls=static_cast<const example::Instance<Sunlight>*>(instance)->controllers;
    return std::none_of(controls.begin(),controls.end(),[](const auto& pair){return pair.second.enabled;});
}
