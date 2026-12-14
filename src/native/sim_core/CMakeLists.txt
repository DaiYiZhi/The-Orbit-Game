cmake_minimum_required(VERSION 3.20)
project(the_orbit_game_sim_core LANGUAGES CXX)

find_package(Threads REQUIRED)
add_library(sim_core_options INTERFACE)
target_compile_features(sim_core_options INTERFACE cxx_std_20)
target_include_directories(sim_core_options INTERFACE "${CMAKE_CURRENT_SOURCE_DIR}/include")
target_link_libraries(sim_core_options INTERFACE Threads::Threads)

set(THE_ORBIT_GAME_SIM_SANITIZER "" CACHE STRING "Instrumentation: empty, address-undefined, or thread")
set_property(CACHE THE_ORBIT_GAME_SIM_SANITIZER PROPERTY STRINGS "" address-undefined thread)
if(CMAKE_CXX_COMPILER_ID MATCHES "GNU|Clang")
    target_compile_options(sim_core_options INTERFACE -Wall -Wextra -Werror -fno-fast-math -ffp-contract=off)
    target_compile_options(sim_core_options INTERFACE $<$<CONFIG:Distribution>:-O3>)
    target_compile_definitions(sim_core_options INTERFACE $<$<CONFIG:Distribution>:NDEBUG>)
endif()
if(THE_ORBIT_GAME_SIM_SANITIZER)
    if(THE_ORBIT_GAME_SIM_SANITIZER STREQUAL "address-undefined")
        set(sanitize -fsanitize=address,undefined)
    elseif(THE_ORBIT_GAME_SIM_SANITIZER STREQUAL "thread")
        set(sanitize -fsanitize=thread)
    else()
        message(FATAL_ERROR "Unknown THE_ORBIT_GAME_SIM_SANITIZER: ${THE_ORBIT_GAME_SIM_SANITIZER}")
    endif()
    target_compile_options(sim_core_options INTERFACE ${sanitize} -g -O1 -fno-omit-frame-pointer -fno-sanitize-recover=all)
    target_link_options(sim_core_options INTERFACE ${sanitize})
endif()

# The shared library exports only the C ABI. Native tests link the same compiled objects.
add_library(sim_core_objects OBJECT
    src/thread_pool.cpp
    src/entity_table.cpp
    src/gravity_field.cpp
    src/gravity_kernel.cpp
    src/controller.cpp
    src/integrator.cpp
    src/orbit_plan.cpp
    src/orbit_step.cpp
    src/adaptive_trail.cpp
    src/spatial_tree.cpp
    src/spatial_query.cpp
    src/world.cpp
    src/abi.cpp
)
target_link_libraries(sim_core_objects PRIVATE sim_core_options)
if(CMAKE_CXX_COMPILER_ID MATCHES "GNU|Clang")
    set_property(SOURCE src/gravity_kernel.cpp APPEND PROPERTY COMPILE_OPTIONS -fno-math-errno)
    if(CMAKE_SYSTEM_PROCESSOR MATCHES "^(x86_64|amd64|AMD64|i[3-6]86)$")
        set_property(SOURCE src/gravity_kernel.cpp APPEND PROPERTY COMPILE_OPTIONS -mprefer-vector-width=256)
    endif()
endif()
set_target_properties(sim_core_objects PROPERTIES POSITION_INDEPENDENT_CODE ON
    CXX_VISIBILITY_PRESET hidden VISIBILITY_INLINES_HIDDEN YES)
add_library(the_orbit_game_sim_core SHARED $<TARGET_OBJECTS:sim_core_objects>)
target_link_libraries(the_orbit_game_sim_core PRIVATE sim_core_options)
target_include_directories(the_orbit_game_sim_core PUBLIC "${CMAKE_CURRENT_SOURCE_DIR}/include")
target_compile_features(the_orbit_game_sim_core PUBLIC cxx_std_20)

option(THE_ORBIT_GAME_SIM_BUILD_TESTS "Build standalone tests and the 10,000-entity benchmark" ON)
if(THE_ORBIT_GAME_SIM_BUILD_TESTS)
    enable_testing()
    add_executable(the_orbit_game_sim_core_bench tests/sim_core_bench.cpp)
    add_executable(test_sim_core tests/test_sim_core.cpp)
    add_executable(test_orbit tests/test_orbit.cpp)
    add_executable(test_adaptive_predict tests/test_adaptive_predict.cpp)
    add_executable(test_collision tests/test_collision.cpp)
    foreach(target IN ITEMS the_orbit_game_sim_core_bench test_sim_core test_orbit test_collision test_adaptive_predict)
        target_link_libraries(${target} PRIVATE sim_core_objects sim_core_options)
    endforeach()
    if(THE_ORBIT_GAME_SIM_SANITIZER STREQUAL "thread" AND CMAKE_CXX_COMPILER_ID STREQUAL "GNU" AND
       CMAKE_HOST_SYSTEM_VERSION MATCHES "[Mm]icrosoft")
        # WSL's randomized executable and DSO addresses can collide with GCC TSan's fixed shadow.
        # Scope the address layout to the instrumented test process.
        find_program(SETARCH_EXECUTABLE setarch REQUIRED)
        set(test_launcher "${SETARCH_EXECUTABLE}" "${CMAKE_HOST_SYSTEM_PROCESSOR}" -R)
    endif()
    foreach(suite IN ITEMS rail massive_window controllers entity_ids determinism abi)
        add_test(NAME sim_core.${suite} COMMAND ${test_launcher} $<TARGET_FILE:test_sim_core> ${suite})
    endforeach()
    foreach(suite IN ITEMS dop853 maneuver guidance)
        add_test(NAME sim_core.${suite} COMMAND ${test_launcher} $<TARGET_FILE:test_orbit> ${suite})
    endforeach()
    add_test(NAME sim_core.adaptive_predict COMMAND ${test_launcher} $<TARGET_FILE:test_adaptive_predict>)
    foreach(suite IN ITEMS intervals planet randomized streams volumes)
        add_test(NAME sim_core.collision.${suite} COMMAND ${test_launcher} $<TARGET_FILE:test_collision> ${suite})
    endforeach()
endif()
