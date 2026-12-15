add_executable(orbit_nbody nbody.cpp)
target_link_libraries(orbit_nbody PRIVATE orbit::engine)
if(WIN32)
    target_link_options(orbit_nbody PRIVATE -municode)
endif()
set_target_properties(orbit_nbody PROPERTIES RUNTIME_OUTPUT_DIRECTORY "${CMAKE_BINARY_DIR}"
                      INSTALL_RPATH "$ORIGIN/../lib")

# Record the actual declared integration defaults and source fingerprints
# without importing REBOUND a second time or requiring a Git checkout.
set(reb_source "${ORBIT_ENGINE_SOURCE_ROOT}/third_party/rebound/src")
set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS
    "${reb_source}/rebound.c" "${reb_source}/integrator_ias15.c"
    "${reb_source}/gravity.c" "${CMAKE_CURRENT_SOURCE_DIR}/../native/kernel.cpp"
    "${CMAKE_CURRENT_SOURCE_DIR}/../native/gravity.cpp" "${CMAKE_CURRENT_SOURCE_DIR}/../native/gravity_opencl.cpp"
    "${CMAKE_CURRENT_SOURCE_DIR}/../native/gravity_cuda.cpp")
file(READ "${reb_source}/rebound.c" reb_text)
string(REGEX MATCH "reb_version_str = \"([^\"]+)\"" matched "${reb_text}")
set(reb_version "${CMAKE_MATCH_1}")
string(REGEX MATCH "ri_ias15.epsilon[ \t]*=[ \t]*([0-9.eE+-]+)" matched "${reb_text}")
set(epsilon "${CMAKE_MATCH_1}")
string(REGEX MATCH "ri_ias15.adaptive_mode[ \t]*=[ \t]*REB_IAS15_([A-Z0-9]+)" matched "${reb_text}")
set(mode "${CMAKE_MATCH_1}")
if(NOT reb_version OR NOT epsilon OR NOT mode)
    message(FATAL_ERROR "Cannot determine the vendored REBOUND integration defaults")
endif()
file(SHA256 "${reb_source}/integrator_ias15.c" ias_sha)
file(SHA256 "${reb_source}/gravity.c" gravity_sha)
file(SHA256 "${CMAKE_CURRENT_SOURCE_DIR}/../native/kernel.cpp" kernel_sha)
file(SHA256 "${CMAKE_CURRENT_SOURCE_DIR}/../native/gravity.cpp" direct_sha)
if(ORBIT_BUILD_GPU)
    file(SHA256 "${CMAKE_CURRENT_SOURCE_DIR}/../native/gravity_opencl.cpp" opencl_sha)
    file(SHA256 "${CMAKE_CURRENT_SOURCE_DIR}/../native/gravity_cuda.cpp" cuda_sha)
endif()
target_compile_definitions(orbit_nbody PRIVATE
    SCI_ENGINE="${PROJECT_VERSION}" SCI_REBOUND="${reb_version}"
    SCI_EPSILON=${epsilon} SCI_MODE="${mode}"
    SCI_IAS_SHA="${ias_sha}" SCI_GRAVITY_SHA="${gravity_sha}" SCI_KERNEL_SHA="${kernel_sha}"
    SCI_DIRECT_SHA="${direct_sha}" SCI_OPENCL_SHA="${opencl_sha}" SCI_CUDA_SHA="${cuda_sha}"
    SCI_SYSTEM="${CMAKE_SYSTEM_NAME}" SCI_ARCH="${CMAKE_SYSTEM_PROCESSOR}"
    SCI_COMPILER="${CMAKE_CXX_COMPILER_ID}-${CMAKE_CXX_COMPILER_VERSION}" SCI_CONFIG="$<CONFIG>")
install(TARGETS orbit_nbody RUNTIME DESTINATION bin COMPONENT Science)
install(FILES README.md DESTINATION manual RENAME nbody.md COMPONENT Science)

if(ORBIT_BUILD_DIAGNOSTICS)
    add_executable(test_gravity gravity_test.cpp)
    target_link_libraries(test_gravity PRIVATE orbit::engine)
    set_target_properties(test_gravity PROPERTIES RUNTIME_OUTPUT_DIRECTORY "${CMAKE_BINARY_DIR}")
endif()

if(ORBIT_BUILD_DIAGNOSTICS AND NOT CMAKE_CROSSCOMPILING)
    add_test(NAME science_gravity COMMAND test_gravity)
    option(ORBIT_TEST_OPENCL "Require a native FP64 OpenCL GPU test" OFF)
    option(ORBIT_TEST_CUDA "Require NVIDIA CUDA FP64 driver tests" OFF)
    if(ORBIT_TEST_CUDA)
        add_test(NAME science_cuda COMMAND test_gravity --cuda)
        add_test(NAME science_cuda_disk COMMAND orbit_nbody --backend cuda --steps 6 --dt 1
                 --bodies 67 --warmup 0 --verify --compare)
        set_tests_properties(science_cuda science_cuda_disk PROPERTIES TIMEOUT 120)
    endif()
    if(ORBIT_TEST_OPENCL)
        add_test(NAME science_opencl COMMAND test_gravity --opencl)
        add_test(NAME science_opencl_disk COMMAND orbit_nbody --backend opencl --steps 6 --dt 1
                 --bodies 67 --warmup 0 --verify --compare)
        set_tests_properties(science_opencl science_opencl_disk PROPERTIES TIMEOUT 120)
    endif()
    add_test(NAME science_parallel COMMAND orbit_nbody --backend direct --threads 3 --bodies 79
             --steps 20 --dt 60 --sample-every 4 --verify --compare)
    add_test(NAME science_direct_binary COMMAND orbit_nbody --backend direct --periods 32 --verify --compare)
    add_test(NAME science_direct_ring COMMAND orbit_nbody --backend direct --fixture ring --threads 4
             --bodies 33 --dt 400 --steps 20 --verify --compare)
    set_tests_properties(science_gravity science_parallel science_direct_binary science_direct_ring
                         PROPERTIES TIMEOUT 45)
    add_test(NAME science_binary COMMAND orbit_nbody --periods 64 --sample-every 8 --verify)
    add_test(NAME science_ring COMMAND orbit_nbody --fixture ring --bodies 17 --dt 60 --steps 40 --verify)
    add_test(NAME science_disk COMMAND orbit_nbody --fixture disk --bodies 32 --steps 32 --dt 90 --verify)
    add_test(NAME science_export COMMAND "${CMAKE_COMMAND}" "-DAPP=$<TARGET_FILE:orbit_nbody>"
             -P "${CMAKE_CURRENT_SOURCE_DIR}/test_export.cmake")
    set_tests_properties(science_binary science_ring science_disk science_export PROPERTIES TIMEOUT 45)
endif()
