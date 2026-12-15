#include "../example.hpp"

namespace {
using namespace example;

struct Attitude {
    uint64_t enabled{};
    std::array<double,4> target{0.,0.,0.,1.};
    double kp{}, kd{};
    bool active(double) const { return enabled != 0; }

    template<class Archive> void pack(Archive& a) {
        for (auto& x : target) a(x);
        a(kp);
        a(kd);
    }

    bool update(std::string_view verb, const OrbitModCommand& cmd, const OrbitModBody& body,
                OrbitModResult&, uint64_t) {
        if (verb == "stop" && !cmd.arg_count) {
            enabled = 0;
            return true;
        }
        if (verb != "hold" || cmd.arg_count != 6 || !body.rotational) return false;
        const double* q = cmd.args;
        const double norm = std::hypot(std::hypot(q[0],q[1]), std::hypot(q[2],q[3]));
        if (std::abs(norm - 1.) > 1.e-9 || q[4] < 0 || q[5] < 0) return false;
        for (int j = 0; j < 4; ++j) target[j] = q[j]/norm;
        kp = q[4];
        kd = q[5];
        enabled = 1;
        return true;
    }

    bool step(Batch& batch, const OrbitModBody& body, const OrbitModWriter* writer) {
        const auto& view = batch.view;
        // Body-frame shortest-arc error conjugate(q) * target. Gains have
        // units of Nm/rad and Nm s/rad respectively.
        const auto& q = body.orientation_xyzw;
        const auto [x,y,z,w] = target;
        const double scalar = q[0]*x + q[1]*y + q[2]*z + q[3]*w;
        Vec v{q[3]*x - q[0]*w - q[1]*z + q[2]*y,
              q[3]*y - q[1]*w - q[2]*x + q[0]*z,
              q[3]*z - q[2]*w - q[0]*y + q[1]*x};
        const double n = std::hypot(v[0], v[1], v[2]);
        const double scale = n > 0 ? std::copysign(2.*std::atan2(n, std::abs(scalar)), scalar)/n : 0.;
        for (int j = 0; j < 3; ++j)
            v[j] = kp * (scale * v[j]) - kd * body.angular_velocity_rad_s[j];
        return emit(writer, body, "hold", ORBIT_MOD_TORQUE, view.time_s, view.next_s, v);
    }
};
} // namespace

extern "C" ORBIT_MOD_EXPORT const OrbitModApi* orbit_mod_get_api(uint32_t abi, uint32_t size) {
    return example::Instance<Attitude>::api("attitude", abi, size);
}

extern "C" ORBIT_MOD_EXPORT bool orbit_mod_passive_v1(const void* instance) {
    const auto& controls=static_cast<const example::Instance<Attitude>*>(instance)->controllers;
    return std::none_of(controls.begin(),controls.end(),[](const auto& pair){return pair.second.enabled;});
}
