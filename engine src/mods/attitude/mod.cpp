#include "../example.hpp"

namespace {
using namespace example;

const OrbitModRotation& properties(const OrbitModView& view,const OrbitModBody& body) {
    // The manifest requires state.rotation.v1. A v1-only host rejects it.
    const auto& extended=*reinterpret_cast<const OrbitModRotationView*>(&view);
    if (!extended.rotations) throw std::invalid_argument("Missing rotation state");
    return extended.rotations[&body-view.bodies];
}

Vec multiply(const double* i,const Vec& v) {
    return {i[0]*v[0]+i[3]*v[1]+i[4]*v[2],
            i[3]*v[0]+i[1]*v[1]+i[5]*v[2],
            i[4]*v[0]+i[5]*v[1]+i[2]*v[2]};
}

struct Attitude {
    uint64_t enabled{};
    std::array<double,4> target{0.,0.,0.,1.};
    double kp{}, kd{}, ready_s{};
    uint64_t automatic{};
    bool active(double) const { return enabled != 0; }

    template<class Archive> void pack(Archive& a) {
        for (auto& x : target) a(x);
        a(kp);
        a(kd);
        a(ready_s);
        a(automatic);
    }

    bool update(std::string_view verb, const OrbitModCommand& cmd, const OrbitModBody& body,
                OrbitModResult&, uint64_t) {
        if (verb == "stop" && !cmd.arg_count) {
            enabled = 0;
            return true;
        }
        if (verb != "hold" || (cmd.arg_count!=4 && cmd.arg_count!=6) || !body.rotational) return false;
        const double* q = cmd.args;
        const double norm = std::hypot(std::hypot(q[0],q[1]), std::hypot(q[2],q[3]));
        automatic=cmd.arg_count==4;
        if (std::abs(norm - 1.) > 1.e-9 || (!automatic && (q[4]<0 || q[5]<0))) return false;
        if (!enabled) ready_s=cmd.view->time_s+properties(*cmd.view,body).delay_s;
        if (!std::isfinite(ready_s)) return false;
        for (int j = 0; j < 4; ++j) target[j] = q[j]/norm;
        kp = automatic ? .15 : q[4];
        kd = automatic ? .8 : q[5];
        enabled = 1;
        return true;
    }

    bool step(Batch& batch, const OrbitModBody& body, const OrbitModWriter* writer) {
        const auto& view = batch.view;
        const double start=std::max(view.time_s,ready_s);
        if (start>=view.next_s) return true;
        const auto& limits=properties(view,body);
        // Body-frame shortest-arc error conjugate(q) * target.
        const auto& q = body.orientation_xyzw;
        const auto [x,y,z,w] = target;
        const double scalar = q[0]*x + q[1]*y + q[2]*z + q[3]*w;
        Vec v{q[3]*x - q[0]*w - q[1]*z + q[2]*y,
              q[3]*y - q[1]*w - q[2]*x + q[0]*z,
              q[3]*z - q[2]*w - q[0]*y + q[1]*x};
        const double n = std::hypot(v[0], v[1], v[2]);
        const double scale = n > 0 ? std::copysign(2.*std::atan2(n, std::abs(scalar)), scalar)/n : 0.;
        const Vec omega{body.angular_velocity_rad_s[0],body.angular_velocity_rad_s[1],body.angular_velocity_rad_s[2]};
        const auto* inertia=limits.inertia_kg_m2;
        for (int j=0;j<3;++j) {
            v[j]=kp*scale*v[j]-kd*omega[j];
            // Automatic gains specify acceleration. The legacy six-argument
            // form specifies torque. Limit the commanded rate, never overwrite
            // a physical angular velocity induced by external loads.
            const double rate=limits.max_rate_rad_s[j];
            if (rate>0.) {
                const double factor=(automatic ? 1. : inertia[j])/(view.next_s-start);
                v[j]=std::clamp(v[j],(-rate-omega[j])*factor,(rate-omega[j])*factor);
            }
        }
        if (automatic) {
            v=multiply(inertia,v);
            const auto momentum=multiply(inertia,omega);
            for (int j=0;j<3;++j) {
                const int a=(j+1)%3,b=(j+2)%3;
                v[j]+=omega[a]*momentum[b]-omega[b]*momentum[a];
            }
        }
        // The shipyard's three ratings define an ellipsoidal torque envelope.
        double usage=0.;
        for (int j=0;j<3;++j) {
            if (!std::isfinite(v[j])) return false;
            if (limits.max_torque_nm[j]>0.) usage=std::hypot(usage,v[j]/limits.max_torque_nm[j]);
        }
        if (usage>1.) for (auto& component:v) component/=usage;
        return emit(writer, body, "hold", ORBIT_MOD_TORQUE, start, view.next_s, v);
    }
};
} // namespace

extern "C" ORBIT_MOD_EXPORT const OrbitModApi* orbit_mod_get_api(uint32_t abi, uint32_t size) {
    return example::Instance<Attitude,2>::api("attitude", abi, size);
}

extern "C" ORBIT_MOD_EXPORT bool orbit_mod_passive_v1(const void* instance) {
    const auto& controls=static_cast<const example::Instance<Attitude,2>*>(instance)->controllers;
    return std::none_of(controls.begin(),controls.end(),[](const auto& pair){return pair.second.enabled;});
}
