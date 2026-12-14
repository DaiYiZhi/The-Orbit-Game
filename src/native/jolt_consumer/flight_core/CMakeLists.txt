cmake_minimum_required(VERSION 3.20)
project(the_orbit_game_flight_core LANGUAGES CXX)

# A separate configure avoids inheriting Jolt's fast-math/SIMD flags. REBOUND
# itself remains the single library loaded by Python; this adapter never links
# or embeds a second copy of the integrator.
get_filename_component(THE_ORBIT_GAME_ROOT "${CMAKE_CURRENT_SOURCE_DIR}/../../../.." ABSOLUTE)
set(REBOUND_SOURCE "${THE_ORBIT_GAME_ROOT}/third_party/rebound/src")
file(SHA256 "${REBOUND_SOURCE}/rebound.h" REBOUND_HEADER_SHA256)
file(STRINGS "${REBOUND_SOURCE}/rebound.c" REBOUND_VERSION_LINE REGEX "^const char\\* reb_version_str =")
string(REGEX MATCH "\"([^\"]+)\"" REBOUND_VERSION_MATCH "${REBOUND_VERSION_LINE}")
set(REBOUND_VERSION "${CMAKE_MATCH_1}")
add_library(the_orbit_game_flight_core SHARED flight_core.cpp display_json.cpp lambert.cpp review.cpp tradeoff.cpp
    burn_fit.cpp forecast.cpp flight_geometry.cpp ship_dynamics.cpp maneuver_session.h event_queue.h work_pool.h)
find_package(Threads REQUIRED)
target_link_libraries(the_orbit_game_flight_core PRIVATE Threads::Threads)
target_compile_features(the_orbit_game_flight_core PRIVATE cxx_std_17)
target_include_directories(the_orbit_game_flight_core PRIVATE "${REBOUND_SOURCE}")
target_compile_definitions(the_orbit_game_flight_core PRIVATE
    THE_ORBIT_GAME_REBOUND_VERSION="${REBOUND_VERSION}"
    THE_ORBIT_GAME_REBOUND_HEADER_SHA256="${REBOUND_HEADER_SHA256}")
target_compile_options(the_orbit_game_flight_core PRIVATE -Wall -Wextra -Werror -fno-fast-math -ffp-contract=off)
target_compile_options(the_orbit_game_flight_core PRIVATE $<$<CONFIG:Distribution>:-O3;-DNDEBUG>)
set_target_properties(the_orbit_game_flight_core PROPERTIES CXX_VISIBILITY_PRESET hidden VISIBILITY_INLINES_HIDDEN YES)
option(THE_ORBIT_GAME_FLIGHT_SANITIZE "Enable address/undefined behavior diagnostics" OFF)
if(THE_ORBIT_GAME_FLIGHT_SANITIZE)
    target_compile_options(the_orbit_game_flight_core PRIVATE -fsanitize=address,undefined -fno-omit-frame-pointer)
    target_link_options(the_orbit_game_flight_core PRIVATE -fsanitize=address,undefined)
endif()
