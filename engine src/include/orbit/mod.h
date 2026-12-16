#ifndef ORBIT_MOD_H
#define ORBIT_MOD_H

/* Trusted in-process modules. Borrowed strings are UTF-8 and NUL terminated.
 * Borrowed arrays and callbacks expire at return. Never throw across this ABI.
 * SI units, inertial Cartesian rows x y z vx vy vz, body-to-world XYZW quaternions.
 */
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define ORBIT_MOD_ABI_VERSION 1u
#define ORBIT_MOD_MAX_STATE_BYTES (1024u * 1024u)
#define ORBIT_MOD_OK 0
#define ORBIT_MOD_INVALID 1
#define ORBIT_MOD_FAILED 2
#define ORBIT_MOD_FORCE 1u
#define ORBIT_MOD_TORQUE 2u
#define ORBIT_MOD_IMPULSE 3u

typedef struct OrbitModBody {
    const char* id;
    uint64_t generation;
    double row[6];
    double orientation_xyzw[4];
    double angular_velocity_rad_s[3]; /* Body axes */
    double mass_kg;
    uint32_t rotational; /* Nonzero when the body supports torque integration */
    uint32_t fixed_mass; /* Previously tail padding on x64. Rail or positive gravity source. */
} OrbitModBody;

typedef struct OrbitModView {
    double time_s;
    double next_s;
    const OrbitModBody* bodies;
    uint32_t body_count;
    uint64_t revision;
} OrbitModView;

/* Only for modules requiring state.rotation.v1. The host passes &base,
 * keeping the v1 view prefix and the OrbitModBody array stride unchanged.
 * An axis limit of zero means the host has no rating for that axis. */
typedef struct OrbitModRotation {
    double inertia_kg_m2[6]; /* current COM, body xx yy zz xy xz yz */
    double max_torque_nm[3], max_rate_rad_s[3], delay_s;
} OrbitModRotation;

typedef struct OrbitModRotationView {
    OrbitModView base;
    const OrbitModRotation* rotations; /* body_count rows in body order */
} OrbitModRotationView;

typedef struct OrbitModCommand {
    const char* verb; /* Local name, e.g. "force" for "sunlight.force". */
    const char* body_id;
    uint64_t generation;
    const double* args;
    uint32_t arg_count;
    const OrbitModView* view; /* Current committed state */
} OrbitModCommand;

typedef struct OrbitModResult {
    double* values;
    uint32_t capacity;
    uint32_t count;
} OrbitModResult;

typedef struct OrbitModInput {
    const char* body_id;
    uint64_t generation;
    const char* channel;
    uint32_t kind;
    double start_s, end_s; /* Impulse uses start_s == end_s */
    double vector[3];     /* Inertial force N, body torque Nm, or inertial delta-v m/s */
    uint32_t has_mass;
    double mass_kg[3];    /* Force polynomial in local seconds, or impulse post-mass in [0] */
} OrbitModInput;

typedef struct OrbitModWriter {
    void* context;
    int32_t (*emit)(void* context, const OrbitModInput* input);
} OrbitModWriter;

typedef struct OrbitModEvent {
    uint64_t sequence;
    double time_s;
    const char* kind;
    const char* const* bodies;
    uint32_t body_count;
} OrbitModEvent;

typedef struct OrbitModReceipt {
    double time_s;
    const OrbitModEvent* events;
    uint32_t event_count;
} OrbitModReceipt;

typedef struct OrbitModApi {
    uint32_t abi_version, struct_size, state_version;
    const char* id;
    void* (*create)(void);
    void (*destroy)(void* instance);
    int32_t (*command)(void* instance, const OrbitModCommand*, OrbitModResult*);
    int32_t (*on_control)(void* instance, const OrbitModView*, const OrbitModWriter*);
    int32_t (*after_commit)(void* instance, const OrbitModReceipt*);
    /* save(instance, NULL, 0, &size) returns the exact byte count. */
    int32_t (*save)(void* instance, uint8_t* bytes, uint32_t capacity, uint32_t* size);
    int32_t (*restore)(void* instance, const uint8_t* bytes, uint32_t size);
} OrbitModApi;

typedef const OrbitModApi* (*OrbitModGetApi)(uint32_t abi_version, uint32_t api_size);
#if defined(_WIN32) && defined(ORBIT_BUILD_MOD)
#define ORBIT_MOD_EXPORT __declspec(dllexport)
#elif defined(_WIN32)
#define ORBIT_MOD_EXPORT
#else
#define ORBIT_MOD_EXPORT __attribute__((visibility("default")))
#endif
ORBIT_MOD_EXPORT const OrbitModApi* orbit_mod_get_api(uint32_t abi_version, uint32_t api_size);

#ifdef __cplusplus
}
#endif
#endif
