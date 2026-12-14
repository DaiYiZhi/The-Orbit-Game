#include "the_orbit_game_sim/gravity_field.h"

#include <cmath>

namespace the_orbit_game::sim {
namespace {
// Only this translation unit opts out of math errno. Keep strict FP64
// sqrt/division, finite-state handling, source order and contraction policy.
#if defined(__GNUC__) && (defined(__x86_64__) || defined(__i386__))
#define THE_ORBIT_GAME_DISPATCH_AVX2
__attribute__((always_inline))
#endif
inline void accumulate_gravity(
    const GravitySourcesSoA& sources,
    const double* __restrict x,
    const double* __restrict y,
    const double* __restrict z,
    double* __restrict gx,
    double* __restrict gy,
    double* __restrict gz,
    size_t count) noexcept {
    const uint32_t m = sources.count;
    const double eps2 = sources.softening_sq;

    for (size_t i = 0; i < count; ++i) {
        gx[i] = 0.0;
        gy[i] = 0.0;
        gz[i] = 0.0;
    }

    // Vectorize across independent entities without reordering the sources.
    for (uint32_t s = 0; s < m; ++s) {
        const double sx = sources.x[s];
        const double sy = sources.y[s];
        const double sz = sources.z[s];
        const double mu = sources.mu[s];
        if (mu <= 0.0) continue;

        for (size_t i = 0; i < count; ++i) {
            const double dx = sx - x[i];
            const double dy = sy - y[i];
            const double dz = sz - z[i];
            const double r2 = dx * dx + dy * dy + dz * dz + eps2;
            const double inv_r = 1.0 / std::sqrt(r2);
            const double factor = mu * inv_r * inv_r * inv_r;
            gx[i] += dx * factor;
            gy[i] += dy * factor;
            gz[i] += dz * factor;
        }
    }
}

#ifdef THE_ORBIT_GAME_DISPATCH_AVX2
__attribute__((target("avx2")))
void gravity_avx2(const GravitySourcesSoA& sources,
                  const double* __restrict x, const double* __restrict y, const double* __restrict z,
                  double* __restrict gx, double* __restrict gy, double* __restrict gz, size_t n) noexcept {
    accumulate_gravity(sources, x, y, z, gx, gy, gz, n);
}
#endif
} // namespace

void compute_gravity_soa(const GravitySourcesSoA& sources,
                         const double* __restrict x, const double* __restrict y, const double* __restrict z,
                         double* __restrict gx, double* __restrict gy, double* __restrict gz, size_t n) noexcept {
#ifdef THE_ORBIT_GAME_DISPATCH_AVX2
    if (__builtin_cpu_supports("avx2"))
        return gravity_avx2(sources, x, y, z, gx, gy, gz, n);
#endif
    accumulate_gravity(sources, x, y, z, gx, gy, gz, n);
}
} // namespace the_orbit_game::sim
