#pragma once
#include <stddef.h>
#include <stdint.h>

#define THE_ORBIT_GAME_API __attribute__((visibility("default")))
#ifdef __cplusplus
extern "C" {
#endif

struct reb_simulation;
/* ABI v1: counts/capacities are element counts, states are row-major x,y,z,
 * vx,vy,vz doubles in simulation units. Callers own all array buffers. Each
 * simulation exclusively owns its context via REBOUND's extras_cleanup.
 * Concurrent calls on one simulation/context are forbidden. Separate
 * simulations are independent. No exception crosses any exported function. */
THE_ORBIT_GAME_API uint32_t the_orbit_game_fc_abi(void);
THE_ORBIT_GAME_API const char* the_orbit_game_fc_rebound_version(void);
THE_ORBIT_GAME_API const char* the_orbit_game_fc_rebound_header(void);
THE_ORBIT_GAME_API size_t the_orbit_game_fc_layout(size_t* output, size_t capacity);
THE_ORBIT_GAME_API int the_orbit_game_fc_attach(struct reb_simulation* sim);
THE_ORBIT_GAME_API int the_orbit_game_fc_detach(struct reb_simulation* sim);
THE_ORBIT_GAME_API int the_orbit_game_fc_states(const struct reb_simulation* sim, const int32_t* indices,
                          size_t count, double* output, size_t capacity);
THE_ORBIT_GAME_API uint64_t the_orbit_game_fc_contexts(void);
THE_ORBIT_GAME_API uint64_t the_orbit_game_fc_calls(const struct reb_simulation* sim);
/* Private single-owner IAS15 fit only. Scratch is a fresh simulation with
 * one physical body and six test-particle variations. Never reuse scratch.
 * The source's Rail and initial state are read-only. Parameters are from
 * the_orbit_game_fc_burn_parameters. Output is SI state[6], then row-major dstate/dv. */
THE_ORBIT_GAME_API int the_orbit_game_fc_variation_api(void* reset);
THE_ORBIT_GAME_API int the_orbit_game_fc_burn_variation(const struct reb_simulation* source, struct reb_simulation* scratch,
    const double* params, size_t count, double* output, size_t capacity);
/* Identical ownership for a two-key direction curve. The scratch simulation
 * has one physical body and nine test-particle variations. Each parameter
 * block holds Isp, start, end, both directions and their 8x9 derivatives.
 * Output[60] contains the SI state followed by a row-major 6x9 Jacobian. */
THE_ORBIT_GAME_API int the_orbit_game_fc_curve_variation(const struct reb_simulation* source, struct reb_simulation* scratch,
    const double* params, size_t count, double* output, size_t capacity);
/* Diagnostics v1, opt-in per context, reset on enable; never serialized.
 * All outputs are uint64: accepted, rejected, checkpoints, checkpoint_bytes,
 * force_calls, rail_queries, rail_evaluations, advances, samples, sampled_rows,
 * batches, rollbacks, checkpoint_wall_ns, integrate_wall_ns, integrate_cpu_ns,
 * sample_wall_ns. Counts describe attempted work, including failed transactions.
 * Read requires capacity >= 16. Invalid operations leave output/state unchanged. */
THE_ORBIT_GAME_API int the_orbit_game_fc_diagnostics_api(void* const* symbols, size_t count);
THE_ORBIT_GAME_API int the_orbit_game_fc_diagnostics(struct reb_simulation*, int enabled);
THE_ORBIT_GAME_API int the_orbit_game_fc_metrics(const struct reb_simulation*, uint64_t* output, size_t capacity);
/* H3 opt-in, default disabled. Cache only immutable burn inputs; stage-dependent
 * fuel and orbital frames retain their original evaluation and arithmetic order.
 * A transaction rollback retains the context's mode. New contexts must opt in.
 * Mode must be 0 or 1. Disabled mode without diagnostics selects the original
 * callback; experiments/diagnostics use a separate owned hook. Foreign callbacks
 * are never replaced. Preparation failure leaves mode and force inputs intact.
 * Extra diagnostics share the existing enable/reset switch: prepare_calls,
 * prepare_wall_ns, force_calls, force_wall_ns, rail_wall_ns, burn_wall_ns.
 * Diagnostic wall timings include instrumentation cost; disable for benchmarks. */
THE_ORBIT_GAME_API int the_orbit_game_fc_force_specialization(struct reb_simulation*, int enabled);
THE_ORBIT_GAME_API int the_orbit_game_fc_force_lanes(struct reb_simulation*, size_t lanes);
THE_ORBIT_GAME_API int the_orbit_game_fc_trajectory_read_parallel(const void*, const double*, size_t samples,
    const int32_t*, size_t bodies, double meters, double* out, size_t capacity, uint8_t* kinds, size_t lanes);
THE_ORBIT_GAME_API int the_orbit_game_fc_force_metrics(const struct reb_simulation*, uint64_t* output, size_t capacity);
THE_ORBIT_GAME_API int the_orbit_game_fc_rail(struct reb_simulation* sim, int fd, size_t offset,
                        size_t frames, size_t bodies, double dt, double g, double softening,
                        const int32_t* indices, const double* masses, size_t count);
THE_ORBIT_GAME_API int the_orbit_game_fc_rail_sample(struct reb_simulation* sim, double t,
                               double* output, size_t capacity);
/* Rail extension v2: TOG_TRK2/hermite-v1, strict closed coverage. */
THE_ORBIT_GAME_API int the_orbit_game_fc_rail_v2(struct reb_simulation*, int fd, size_t offset,
    size_t frames, size_t bodies, double dt, double g, double softening,
    const int32_t* indices, const double* masses, size_t count, double start, double end);
/* Particle inputs must already be in the translated inertial frame. Origin
 * follows the tangent of the selected Rail row at the initial knot (-1 off). */
THE_ORBIT_GAME_API int the_orbit_game_fc_rail_inertial_v2(struct reb_simulation*, int fd, size_t offset,
    size_t frames, size_t bodies, double dt, double g, double softening,
    const int32_t* indices, const double* masses, size_t count, double start, double end, int32_t origin);
/* Explicit SSB tangent at epoch, six doubles in Rail units. Configuration
 * accepts particles already in that frame (including snapshot restores).
 * Rebase is a distinct operation at an accepted IAS15 boundary. It changes
 * the Rail and independent particles together and retires the live window.
 * Previously retained windows stay in their original frame. */
THE_ORBIT_GAME_API int the_orbit_game_fc_rail_frame_v2(struct reb_simulation*, int fd, size_t offset,
    size_t frames, size_t bodies, double dt, double g, double softening,
    const int32_t* indices, const double* masses, size_t count, double start, double end,
    double epoch, const double* origin);
THE_ORBIT_GAME_API int the_orbit_game_fc_rebase(struct reb_simulation*, double epoch, const double* origin);
THE_ORBIT_GAME_API int the_orbit_game_fc_rail_selected(const struct reb_simulation*, double t, size_t body,
    double* output, size_t capacity);
/* Bind particle layout, without changing integrator state. The follower row
 * already holds the relative six-vector. (-1, -1) clears the layout on lock. */
THE_ORBIT_GAME_API int the_orbit_game_fc_relative_pair(struct reb_simulation*, int32_t follower, int32_t anchor);
THE_ORBIT_GAME_API int the_orbit_game_fc_bind(struct reb_simulation* sim, void (*after)(struct reb_simulation*));
THE_ORBIT_GAME_API int the_orbit_game_fc_error(struct reb_simulation* sim, int clear);
struct FCSegment;
struct FCThrustKey;
struct FCDirectionKey;
struct FCBurnInput { void* plan; int32_t particle, segment; double start, meters; };
// The original five REBOUND symbols may be followed by save_to_stream,
// output_free_stream, free_pointers, init and input_fields for byte checkpoints.
THE_ORBIT_GAME_API int the_orbit_game_fc_rebound_api(void* const* symbols, size_t count);
THE_ORBIT_GAME_API int the_orbit_game_fc_plan_create(const struct FCSegment*, size_t, const struct FCThrustKey*, size_t,
                               const struct FCDirectionKey*, size_t, double fuel, double dry, void** output);
THE_ORBIT_GAME_API void the_orbit_game_fc_plan_free(void* plan);
THE_ORBIT_GAME_API double the_orbit_game_fc_plan_fuel(void* plan, double elapsed);
THE_ORBIT_GAME_API double the_orbit_game_fc_plan_next(void* plan, double now, double start, double target);
THE_ORBIT_GAME_API int the_orbit_game_fc_plan_active(void* plan, double elapsed);
/* Absolute-time queries use the same rounded boundaries as plan_next and plan_due.
 * left != 0 selects the fuel immediately before any impulses at now. */
THE_ORBIT_GAME_API double the_orbit_game_fc_plan_fuel_at(void* plan, double now, double epoch, int left);
THE_ORBIT_GAME_API int the_orbit_game_fc_plan_active_at(void* plan, double now, double epoch);
THE_ORBIT_GAME_API int the_orbit_game_fc_plan_due(void* plan, double now, double start, int32_t* output, size_t capacity);
THE_ORBIT_GAME_API int the_orbit_game_fc_burns(struct reb_simulation*, const struct FCBurnInput*, size_t);
/* Read-only stream telemetry. Particle-ordered source-unit rows and immutable
 * plan handles for this side of the window. Discard private output on error. */
THE_ORBIT_GAME_API int the_orbit_game_fc_sample_thrust(const struct reb_simulation*, const struct FCBurnInput*,
    size_t count, const double* rows, size_t row_count, double time, double factor,
    double* output, size_t capacity);
THE_ORBIT_GAME_API int the_orbit_game_fc_kick(struct reb_simulation*, void* plan, int32_t segment, int32_t particle, double meters);
THE_ORBIT_GAME_API int the_orbit_game_fc_advance(struct reb_simulation*, double target);
/* Maneuver session v1. Stable body IDs are sorted by the owner into slots for
 * one generation. The session shares immutable plan handles, never caller
 * arrays. Output spans are borrowed until the next mutation of this context.
 * Nothing containing a pointer may be serialized. */
struct FCExecution {
    void *plan, *pending;
    double epoch, replacement, balance;
    int32_t particle, status, cursor, burn;
};
struct FCChange {
    double time, balance;
    int32_t slot, status, burn, replaced, error, cursor;
};
struct FCNode {
    double time, state[6], relative[6], direction[3];
    int32_t slot, segment, replaced;
};
struct FCSessionBatch {
    uint32_t version, size;
    double next;
    const struct FCChange* changes;
    size_t change_count;
    const struct FCNode* nodes;
    size_t node_count;
    int32_t event, force_changed;
};
THE_ORBIT_GAME_API int the_orbit_game_fc_plan_frame(void* plan, double epoch, const double* state);
THE_ORBIT_GAME_API int the_orbit_game_fc_session_bind(struct reb_simulation*, void* reset, double meters,
    const struct FCExecution*, size_t count, size_t stride, int reset_forces);
THE_ORBIT_GAME_API int the_orbit_game_fc_session_step(struct reb_simulation*, double target, int record,
    const int32_t* projection, size_t columns, double* left, size_t capacity, struct FCSessionBatch*);
THE_ORBIT_GAME_API int the_orbit_game_fc_session_abort(struct reb_simulation*, int32_t slot, int32_t error, struct FCSessionBatch*);
/* Copy a complete, stable burn interval in slot order. Returns 1 on success,
 * 0 for a sparse or transitional batch, and -1 for invalid arguments.
 * Call only after accepting the transaction and before the next mutation. */
THE_ORBIT_GAME_API int the_orbit_game_fc_session_balances(const struct reb_simulation*, double* balances, size_t count);
/* Isolated prediction only. Up to eight existing event-free display windows.
 * On failure discard the private job and its unpublished output workspace. */
THE_ORBIT_GAME_API int the_orbit_game_fc_session_coast(struct reb_simulation*, const double* stops, size_t windows,
    const double* times, size_t samples, const int32_t* projection, size_t columns,
    double* rows, size_t capacity, uint8_t* kinds, size_t* written);
/* Optional local Jolt transaction for a synchronized, single-session window.
 * Acceptance preserves the borrowed batch until the next context mutation.
 * On rollback discard the borrowed batch and rebind from the accepted view. */
THE_ORBIT_GAME_API int the_orbit_game_fc_stage(struct reb_simulation*);
THE_ORBIT_GAME_API int the_orbit_game_fc_finish_stage(struct reb_simulation*, int accept);
/* Conservative display-curve filter only. Each start/end pointer spans count
 * SI six-vectors, on the outgoing/incoming side of the corresponding event.
 * The caller discards the private mask on failure. Only Jolt decides contact. */
THE_ORBIT_GAME_API int the_orbit_game_fc_review_candidates(size_t count, size_t pilot, size_t intervals,
    const double* const* starts, const double* const* ends, const double* times,
    const double* radii, uint8_t* mask, size_t capacity);
/* Up to 21 independent Lambert cells. Each input is two SI six-vectors
 * and flight seconds. Each accepted output is two impulses, offset and speed. */
THE_ORBIT_GAME_API int the_orbit_game_fc_lambert_row(const double*, size_t count, double mu, double radius,
    double clearance, const double* terminal, double*, size_t capacity, int32_t* status);
/* Flight estimates with coverage, periapsis and budget checks. Input rows
 * contain time, coverage flag and SI six-vector. See lambert.cpp for the
 * nine physical parameters and the 15 output columns per cell. */
THE_ORBIT_GAME_API int the_orbit_game_fc_window_row(const double* departures, size_t count, const double* arrival,
    const double* params, const double* terminal, double* output, size_t capacity, int32_t* status);
/* Positive-clearance, matched-speed transfers only. Two one-turn estimates
 * per departure, sorted by eccentric anomaly change. A double root uses the
 * first slot. Same 15 SI columns and per-arc statuses as the_orbit_game_fc_window_row.
 * Capacities are in doubles and int32_t entries respectively. */
THE_ORBIT_GAME_API int the_orbit_game_fc_window_one_rev(const double* departures, size_t count, const double* arrival,
    const double* params, double* output, size_t capacity, int32_t* status, size_t status_capacity);
/* One plan's right-hand event states in SI, [count][ship,primary][position,velocity][3].
 * Return the smallest osculating periapsis altitude only if every row is valid. */
THE_ORBIT_GAME_API int the_orbit_game_fc_min_periapsis(const double* states, size_t count, double mu,
    double primary_radius, double* minimum);

/* Minimize two nonnegative costs. Input is 1..1024 pairs [resource, time].
 * Writes four size_t values on success: chosen, cheapest and earliest input
 * indices (zero-based), then the number of distinct nondominated pairs.
 * The weight is in [0,1]. Equal scores prefer resource, time, then index. */
THE_ORBIT_GAME_API int the_orbit_game_fc_tradeoff(const double* costs, size_t count, double time_weight,
    size_t* output, size_t capacity);

/* The caller pins one immutable display mapping per validated descriptor.
 * Reads may run concurrently. Free it after the last read has returned. */
THE_ORBIT_GAME_API int the_orbit_game_fc_forecast_open(int fd, size_t offset, size_t frames, size_t bodies,
    double dt, int hermite, double start, double end, void** handle);
THE_ORBIT_GAME_API void the_orbit_game_fc_forecast_free(void* handle);
/* [column][epoch][7] (FT2 / FT3) or [epoch][column][6] (reference states).
 * Output remains private until success. */
THE_ORBIT_GAME_API int the_orbit_game_fc_forecast_rail(const void* handle, const double* times, size_t epochs,
    const int32_t* columns, size_t count, double scale, int tracks, double* out, size_t capacity);
/* Time-major SI (or consistent source-unit) six-vectors. Each pair names a
 * craft in states and a reference in centers, which may alias states. */
THE_ORBIT_GAME_API int the_orbit_game_fc_forecast_refine(const double* times, size_t epochs,
    const double* states, size_t bodies, const double* centers, size_t references,
    const int32_t* pairs, size_t count, double* out, size_t limit, size_t* written);

/* Detailed ship types. Stages are immutable, ordered from empty to full,
 * with one downstream dry+fuel aggregate per outlet. All pointers are
 * borrowed only for the call. Counts are in records, capacities in doubles.
 * Six inertia components are xx,yy,zz,xy,xz,yz. SI, body XYZ, XYZW. */
struct FCShipStage {
    double base, limit, initial, center[3], inertia[6], tank[3], specific[3];
};
struct FCShipMass {
    const struct FCShipStage* stages;
    size_t count;
    double dry;
};
struct FCShipControl { double torque[3], rate[3]; }; /* Nm, rad/s */
struct FCShipArc {
    double start, end, q[4], axis[3], speed, acceleration;
};
struct FCShipMount {
    const struct FCShipMass* mass;
    void *plan, *pending;
    double epoch, replacement, fuel;
    size_t slot;
    double arm[3], q[4], end_q[4];
    const struct FCShipArc* arcs;
    size_t count;
    double elapsed, spacing;
};
/* Sample[13]: COM, inertia, three axial accelerations and pitch-90 time
 * without delay. NULL control means no actuators. Optional balances in
 * stage order. For a COM-only query use capacity 3 and NULL control. */
THE_ORBIT_GAME_API int the_orbit_game_fc_ship_sample(const struct FCShipMass*, double fuel,
    const struct FCShipControl*, double* out, size_t capacity, double* balances, size_t count);
THE_ORBIT_GAME_API int the_orbit_game_fc_ship_centers(const struct FCShipMass*, const double* fuels,
    size_t count, double* xyz, size_t capacity);
/* Turn[5]: rate, acceleration, rest-to-rest duration, ramp and braking time.
 * A null axis reserves a turn in any transverse direction. */
THE_ORBIT_GAME_API int the_orbit_game_fc_ship_turn(const struct FCShipMass*, double fuel,
    const struct FCShipControl*, const double* axis, double angle, double speed,
    double* out, size_t capacity);
THE_ORBIT_GAME_API int the_orbit_game_fc_ship_arc(const struct FCShipArc*, double time, double* out, size_t capacity);
/* Add two lever arms to private Jolt rows. Absolute time is epoch+offset.
 * An impulse on a nonzero chord's right endpoint belongs to the next chord.
 * For edges, a short buffer returns 12 with the required count in written. */
THE_ORBIT_GAME_API int the_orbit_game_fc_ship_sweep(const struct FCShipMount*, size_t count,
    double epoch, double start, double end, double* rows, size_t capacity);
THE_ORBIT_GAME_API int the_orbit_game_fc_ship_edges(const struct FCShipMount*, size_t count,
    double epoch, double start, double end, double* out, size_t capacity, size_t* written);

// Dense [epochs,bodies,6] SI states. Keep every possible participant
// in the [epochs-1,bodies] mask, including all pairs on the same chord.
THE_ORBIT_GAME_API int the_orbit_game_fc_sweep_candidates(const double* states, size_t epochs, size_t bodies,
    const double* extents, const uint32_t* owners, uint8_t* mask, size_t capacity);
// Event-free local flight only. Commit individually reviewed windows before
// the first candidate, returning the completed count even on later failure.
THE_ORBIT_GAME_API int the_orbit_game_fc_flight_coast(struct reb_simulation*, double target, double window,
    double knot_dt, int32_t anchor, double rebase_radius, const int32_t* ids, size_t bodies,
    const double* extents, const uint32_t* owners, size_t* completed, double* timings, size_t capacity);
// Fixed mounts and constant-rate ports. Keep the original anchor even
// when neither its hull nor its port is in the compact output catalog.
THE_ORBIT_GAME_API int the_orbit_game_fc_sweep_batch(const double* states, size_t epochs, size_t bodies,
    const int32_t* indices, const double* radii, size_t count, const double* ports, size_t port_count,
    const double* offsets, const int32_t* slots, size_t shapes, const int32_t* chords,
    const double* times, size_t frames, double* output, size_t capacity);
/* Prepare a single Jolt query. No contact decision is made here. Each port
 * descriptor holds a shape slot, local lever arm, XYZW attitude and goal,
 * body angular velocity, angle remaining and rate. Positions are in metres. */
THE_ORBIT_GAME_API int the_orbit_game_fc_sweep_rows(const double* before, const double* after, size_t bodies,
    size_t stride, const int32_t* indices, const double* radii, size_t count,
    const double* ports, size_t port_count, double start, double end, double* out, size_t capacity);
/* Port telemetry from a short, already relative SI six-vector. Each port
 * is [local arm (3), body-to-inertial XYZW (4), body angular velocity (3)].
 * Writes target-frame p,v, angle/roll in degrees, alignment and suggested mm/s. */
THE_ORBIT_GAME_API int the_orbit_game_fc_port_state(const double* delta, const double* own, const double* target,
    double approach_speed, double* out, size_t capacity);
/* P5 extension. Distinct Rail contexts, common initial/target time, stable
 * caller order. All integrator states and trajectory caches commit together.
 * Total staged trajectory <=16 MiB, 1..256 groups, 1..4 execution lanes.
 * Failed index is in caller order; -1 denotes admission/resource failure. */
THE_ORBIT_GAME_API int the_orbit_game_fc_group_api(void* independent_integrate);
THE_ORBIT_GAME_API int the_orbit_game_fc_group_mirror(struct reb_simulation*, struct reb_simulation* const*, size_t count,
    const int32_t* parent_indices, size_t particles, int commit, uint8_t* changed);
THE_ORBIT_GAME_API int the_orbit_game_fc_group_advance(struct reb_simulation* const*, size_t count,
    double target, int trajectory, size_t workers, int32_t* failed_group);
THE_ORBIT_GAME_API int32_t the_orbit_game_fc_error_particle(const struct reb_simulation*);
/* Trajectory extension v1. Advance records only accepted IAS15 steps, with one
 * complete checkpoint. A resource boundary may return an accepted reached<t.
 * Query never integrates or modifies the simulation. Error leaves output alone.
 * Bound samples to 262144 position rows. Empty/missing coverage is error 13.
 * info: committed accepted count, step-time FNV64, cache bytes, cache steps. */
/* Optional third symbol is the vendored IAS15 allocator, for rebase before
 * the first step or following a discontinuity that reset the integrator. */
THE_ORBIT_GAME_API int the_orbit_game_fc_trajectory_api(void* const*, size_t);
THE_ORBIT_GAME_API int the_orbit_game_fc_trajectory_advance(struct reb_simulation*, double target);
THE_ORBIT_GAME_API int the_orbit_game_fc_trajectory_sample(const struct reb_simulation*, const double* times, size_t samples,
    const int32_t* ids, size_t bodies, double meters, double* output, size_t capacity);
/* Contact-only view in the instantaneous pair anchor frame. Reads the
 * follower's accepted differential polynomial directly. */
THE_ORBIT_GAME_API int the_orbit_game_fc_trajectory_pair_frame(const struct reb_simulation*, const double* times, size_t samples,
    const int32_t* ids, size_t bodies, double meters, double* output, size_t capacity);
THE_ORBIT_GAME_API int the_orbit_game_fc_trajectory_info(const struct reb_simulation*, uint64_t* output, size_t capacity);
THE_ORBIT_GAME_API int the_orbit_game_fc_trajectory_intervals(const struct reb_simulation*, double* output, size_t capacity);
/* v1 sample nature: 0 exact accepted state, 1 polynomial display query.
 * Event sides are assigned by the event owner after its discrete commit. */
THE_ORBIT_GAME_API int the_orbit_game_fc_trajectory_kinds(const struct reb_simulation*, const double* times, size_t count,
                                     uint8_t* output, size_t capacity);
/* H1: retain a read-only sealed window, including its post-event endpoint.
 * The handle owns coefficients and a read-only Rail mapping, never a solver.
 * Caller frees exactly once. Cost excludes immutable file-backed Rail pages.
 * Sampling is transactional and uses the same FP64 evaluator as the live view. */
THE_ORBIT_GAME_API int the_orbit_game_fc_trajectory_retain(const struct reb_simulation*, void** handle, size_t* bytes);
THE_ORBIT_GAME_API void the_orbit_game_fc_trajectory_free(void* handle);
THE_ORBIT_GAME_API uint64_t the_orbit_game_fc_trajectory_handles(void);
THE_ORBIT_GAME_API int the_orbit_game_fc_trajectory_read(const void* handle, const double* times, size_t samples,
    const int32_t* ids, size_t bodies, double meters, double* output, size_t capacity, uint8_t* kinds);
/* Private, unpublished output only. Supply exactly one of sim or sealed.
 * No overlap with inputs. Discard the entire output on error. Kinds optional. */
THE_ORBIT_GAME_API int the_orbit_game_fc_trajectory_fill(const struct reb_simulation* sim, const void* sealed,
    const double* times, size_t samples, const int32_t* ids, size_t bodies, double meters,
    double* output, size_t capacity, uint8_t* kinds, size_t kind_capacity, int pair_frame);
/* Mixed state indices: dynamic >= 0, rail = -2-index. With an active pair,
 * INT32_MIN reads its raw relative state in live and retained samples. */
#define THE_ORBIT_GAME_FC_PAIR_DELTA INT32_MIN
/* Batch output is
 * [time][body][6], scaled by meters. No event may occur within this batch;
 * the caller owns event admission. At most 8 samples form one transaction.
 * On error *completed is zero, output is untouched and the complete integrator
 * is restored to the batch entry. Capacity is in doubles. */
THE_ORBIT_GAME_API int the_orbit_game_fc_sample(struct reb_simulation*, const int32_t*, size_t, double meters,
                          double* output, size_t capacity);
THE_ORBIT_GAME_API int the_orbit_game_fc_batch(struct reb_simulation*, const double* times, size_t samples,
                         const int32_t*, size_t bodies, double meters,
                         double* output, size_t capacity, size_t* completed);
/* Display only: states [N][7] = x,y,z,vx,vy,vz,m. Output [N][17] contains
 * 14 gateway orbit fields followed by gx,gy,gz. NaN encodes an undefined
 * field. Equal ids suppress self gravity. Flags: 1 orbits, 2 gravity. */
THE_ORBIT_GAME_API int the_orbit_game_fc_display(const double* states,const int32_t* ids,size_t count,
                           double g,double softening,int32_t primary,unsigned flags,
                           double* output,size_t capacity);

/* Entries follow the original kinematic catalog. sorted_row is the numeric
 * kernel's row; gravity_row handles duplicate public IDs with last-row wins.
 * prefix is an already escaped JSON object prefix ready for the first field. */
typedef struct {
    size_t sorted_row, gravity_row;
    int32_t id_group;
    double mass;
    const char* prefix;
} TheOrbitGameDisplayBody;
typedef struct {
    double acceleration[3];
    const char* json_fields;
} TheOrbitGameDisplayThrust;
typedef struct {
    const char* data;
    size_t size;
    void* owner;
} TheOrbitGameDisplayJson;
/* rows is catalog-ordered FP64 [count][6]. thrust is optional. header_prefix
 * includes the opening bodies array. Release the result after consuming data. */
THE_ORBIT_GAME_API int the_orbit_game_fc_display_json(const TheOrbitGameDisplayBody* catalog, const double* rows, size_t count,
                                 double g, const TheOrbitGameDisplayThrust* thrust, const char* header_prefix,
                                 TheOrbitGameDisplayJson* result);
THE_ORBIT_GAME_API void the_orbit_game_fc_display_json_free(void* owner);

#ifdef __cplusplus
}
#endif
