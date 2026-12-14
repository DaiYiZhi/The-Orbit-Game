#pragma once
#include "flight_core.h"

#ifdef __cplusplus
extern "C" {
#endif

/* SI, FP64. Burn timing returns duration and acceleration-weighted centre.
 * Schedule inputs are [start, isp] and [dv_x, dv_y, dv_z] per impulse.
 * Output is [start, duration, ux, uy, uz] per burn, committed on success.
 * An unbounded upper time limit is allowed. */
THE_ORBIT_GAME_API int the_orbit_game_fc_burn_timing(double mass, double isp, double thrust, double dv,
                                double* out, size_t capacity);
THE_ORBIT_GAME_API int the_orbit_game_fc_burn_schedule(const double* nodes, const double* vectors, size_t count,
    double mass, double dry, double thrust, double limit, double shift, int nose,
    double* out, size_t capacity);

/* Two inertial burns. Output[76] contains epoch, arrival, mass, thrust,
 * followed by two blocks of Isp, start offset, end offset, unit direction
 * and row-major d(start,end,ux,uy,uz)/d(six controls). */
enum { FC_BURN_ARC_SIZE = 6+5*6, FC_BURN_PARAMETERS = 4+2*FC_BURN_ARC_SIZE };
enum { FC_CURVE_ARC_SIZE = 9+8*9, FC_CURVE_PARAMETERS = 4+2*FC_CURVE_ARC_SIZE };
THE_ORBIT_GAME_API int the_orbit_game_fc_burn_parameters(const double* nodes, const double* vectors,
    double mass, double dry, double thrust, double epoch, double arrival, double* output, size_t capacity);

/* A prediction worker lends one synchronous evaluation function. It receives
 * width parameters, writes six residuals and returns 0 for success, 1 for an
 * infeasible probe, or -1 to immediately abort. No pointers escape this call.
 * Output is [accepted parameters, initial residual, final residual, iterations].
 * The solver never integrates or changes live state. */
typedef int (*FCFitEvaluate)(const double* parameters, double* residual);
THE_ORBIT_GAME_API int the_orbit_game_fc_burn_solve(const double* seed, size_t width, double scale,
    int timing, int match_velocity, FCFitEvaluate evaluate, double* out, size_t capacity);

/* Two-burn velocity match, six controls, fixed arrival. Allow a second
 * block of five corrections only if five accepted steps still miss the
 * requested endpoint tolerances. Callback and output layout as above. */
THE_ORBIT_GAME_API int the_orbit_game_fc_burn_solve_match(const double* seed, size_t width, double scale,
    double position_tolerance_m, double speed_tolerance_m_s,
    FCFitEvaluate evaluate, double* out, size_t capacity);

/* Optional row-major 6x6 Jacobian of the unweighted residual. Return 1
 * for an unsupported iterate to resume ordinary finite differences. */
typedef int (*FCFitJacobian)(const double* parameters, double* jacobian);
THE_ORBIT_GAME_API int the_orbit_game_fc_burn_solve_variational(const double* seed, size_t width, double scale,
    double position_tolerance_m, double speed_tolerance_m_s, FCFitJacobian derivative,
    FCFitEvaluate evaluate, double* out, size_t capacity);

/* Two burns at fixed total duration. base[10] holds start, end, duration
 * budget, first duration centre and two inertial unit vectors. controls[9]
 * adjust the duration split, two tangent-plane centres and two bends.
 * Output consists of two [start,duration,initial xyz,final xyz] rows. */
THE_ORBIT_GAME_API int the_orbit_game_fc_curve_schedule(const double* base, size_t base_count, const double* controls,
    size_t width, double* out, size_t capacity);
/* Epoch, arrival, initial mass, thrust, then Isp, start and end offsets,
 * two directions and the row-major 8x9 schedule derivative per arc. */
THE_ORBIT_GAME_API int the_orbit_game_fc_curve_parameters(const double* base, size_t base_count, const double* controls,
    size_t width, double epoch, double arrival, double mass, double thrust, double isp,
    double* out, size_t capacity);
/* The evaluator receives the 16 schedule values, returning unscaled SI
 * terminal residuals. On success return the two rows, residual[6], rounds. */
THE_ORBIT_GAME_API int the_orbit_game_fc_curve_solve(const double* base, size_t base_count, double position_tolerance_m,
    double speed_tolerance_m_s, FCFitEvaluate evaluate, double* out, size_t capacity);
/* The optional derivative receives nine controls and fills 6x9 unscaled
 * row-major derivatives. Return 1 for a finite-difference fallback. */
THE_ORBIT_GAME_API int the_orbit_game_fc_curve_solve_variational(const double* base, size_t base_count, double position_tolerance_m,
    double speed_tolerance_m_s, FCFitJacobian derivative, FCFitEvaluate evaluate, double* out, size_t capacity);

#ifdef __cplusplus
}
#endif
