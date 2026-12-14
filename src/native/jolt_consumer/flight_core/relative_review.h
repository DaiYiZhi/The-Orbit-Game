#pragma once
#include "flight_core.h"

// Private read-only previews. Each curve is [4][3] doubles in SI, times
// contains count+1 strictly increasing epochs. No pointer survives the call.
extern "C" {
// The knot map shares one row selection across bodies. Nonnegative entries
// index position/velocity rows. Negative entries -1-i index event i in
// [events][left,right][xyz,vxyz]. Output capacity is in doubles.
THE_ORBIT_GAME_API int the_orbit_game_fc_review_curves(const double* times, const int32_t* map, size_t count,
    const double* positions, const double* velocities, size_t rows,
    const double* events, size_t event_count, double* out, size_t capacity);
THE_ORBIT_GAME_API int the_orbit_game_fc_review_closest(const double* curves, const double* times, size_t count,
    double start, double stop, double* distance, double* when);

// Rows are [t0,t1,first_xyz,last_xyz]. Capacity is measured in rows.
// Start with cursor=0 and keep the input immutable until written<capacity.
// The cursor is a dyadic subdivision index. Only Jolt can report a contact.
THE_ORBIT_GAME_API int the_orbit_game_fc_review_chords(const double* curves, const double* times, size_t count,
    double radius, double until, uint64_t* cursor, double* out, size_t capacity, size_t* written);
}
