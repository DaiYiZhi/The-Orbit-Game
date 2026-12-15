# Included when ORBIT_BUILD_JOLT is selected. Keep the vendored library's
# build options local to this worker, including its floating-point settings.
function(orbit_build_contact_worker)
    set(PHYSICS_REPO_ROOT "${ORBIT_ENGINE_SOURCE_ROOT}/third_party/jolt")
    set(consumer "${ORBIT_ENGINE_SOURCE_ROOT}/src/native/jolt_consumer")
    find_package(Threads REQUIRED)
    set(JPH_BUILD_SHARED_LIBS OFF)
    set(DOUBLE_PRECISION ON)
    set(OBJECT_LAYER_BITS 16)
    set(ENABLE_OBJECT_STREAM ON)
    set(JPH_USE_DX12 OFF)
    set(JPH_USE_VK OFF)
    set(JPH_USE_MTL OFF)
    set(JPH_USE_CPU_COMPUTE OFF)
    # JoltConsumer implements BroadPhaseLayerInterface::GetBroadPhaseLayerName.
    # Jolt declares this virtual function only in profiling configurations.
    set(PROFILER_IN_DISTRIBUTION ON)
    set(JPH_USE_EXTERNAL_PROFILE OFF)
    include("${PHYSICS_REPO_ROOT}/Jolt/Jolt.cmake")

    add_executable(orbit_jolt "${consumer}/JoltConsumer.cpp")
    set_target_properties(orbit_jolt PROPERTIES OUTPUT_NAME JoltConsumer)
    target_link_libraries(orbit_jolt PRIVATE Jolt::Jolt Threads::Threads)
    if(WIN32)
        target_link_libraries(orbit_jolt PRIVATE ws2_32)
        target_compile_definitions(Jolt PUBLIC NOMINMAX)
    endif()
    if(CMAKE_CXX_COMPILER_ID MATCHES "GNU|Clang")
        # The SDK's -Werror policy does not apply to upstream code or its
        # standalone CLI. The consumer must retain all finite-value checks.
        foreach(target IN ITEMS Jolt orbit_jolt)
            target_compile_options(${target} PRIVATE -Wno-error -Wno-unknown-pragmas -fno-fast-math)
            if(MINGW AND CMAKE_CXX_COMPILER_ID STREQUAL "GNU")
                target_compile_options(${target} PRIVATE -Wa,-mbig-obj)
            endif()
        endforeach()
    endif()
endfunction()

orbit_build_contact_worker()
