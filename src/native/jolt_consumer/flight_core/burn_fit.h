#pragma once
#include "flight_core.h"

#ifdef __cplusplus
extern "C" {
#endif

/* SI, FP64. Burn timing returns duration and acceleration-weighted centre.
 * Schedule inputs are [start, isp] and [dv_x, dv_y, dv_z] per impulse.
 * Output is [start, duration, ux, uy, uz] per burn, committed on success.
 * An unbounded upper time limit is allowed. */
CDE2_API int cde2_fc_burn_timing(double mass, double isp, double thrust, double dv,
                                double* out, size_t capacity);
CDE2_API int cde2_fc_burn_schedule(const double* nodes, const double* vectors, size_t count,
    double mass, double dry, double thrust, double limit, double shift, int nose,
    double* out, size_t capacity);

/* A prediction worker lends one synchronous evaluation function. It receives
 * width parameters, writes six residuals and returns 0 for success, 1 for an
 * infeasible probe, or -1 to immediately abort. No pointers escape this call.
 * Output is [accepted parameters, initial residual, final residual, iterations].
 * The solver never integrates or changes live state. */
typedef int (*FCFitEvaluate)(const double* parameters, double* residual);
CDE2_API int cde2_fc_burn_solve(const double* seed, size_t width, double scale,
    int timing, int match_velocity, FCFitEvaluate evaluate, double* out, size_t capacity);

#ifdef __cplusplus
}
#endif
