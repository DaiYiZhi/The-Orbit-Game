# Included in the engine project after install(EXPORT OrbitTargets ...).
include(CMakePackageConfigHelpers)
set(_orbit_config_dir lib/cmake/orbit_engine)
set(_orbit_sdk_dir share/orbit_engine/sdk)
configure_package_config_file(
    "${CMAKE_CURRENT_LIST_DIR}/orbit_engineConfig.cmake.in"
    "${CMAKE_CURRENT_BINARY_DIR}/orbit_engineConfig.cmake"
    INSTALL_DESTINATION "${_orbit_config_dir}")
write_basic_package_version_file(
    "${CMAKE_CURRENT_BINARY_DIR}/orbit_engineConfigVersion.cmake"
    VERSION "${PROJECT_VERSION}" COMPATIBILITY SameMinorVersion)
install(FILES
    "${CMAKE_CURRENT_BINARY_DIR}/orbit_engineConfig.cmake"
    "${CMAKE_CURRENT_BINARY_DIR}/orbit_engineConfigVersion.cmake"
    "${CMAKE_CURRENT_LIST_DIR}/OrbitMod.cmake"
    DESTINATION "${_orbit_config_dir}")
install(DIRECTORY "${CMAKE_CURRENT_LIST_DIR}/template" DESTINATION "${_orbit_sdk_dir}"
    PATTERN "frontend" EXCLUDE)
install(FILES "${CMAKE_CURRENT_LIST_DIR}/../docs/sdk.md" DESTINATION "${_orbit_sdk_dir}")

if(ORBIT_BUILD_DIAGNOSTICS AND ORBIT_BUILD_HOST AND NOT CMAKE_CROSSCOMPILING)
    enable_testing()
    # An instrumented SDK requires its client to link the same sanitizer
    # runtimes first. Do not inherit build-tree paths or the engine's rpath.
    string(TOUPPER "${CMAKE_BUILD_TYPE}" _orbit_config)
    string(REGEX MATCHALL "-fsanitize=[a-zA-Z0-9,_-]+" _orbit_sanitizers
        "${CMAKE_CXX_FLAGS} ${CMAKE_CXX_FLAGS_${_orbit_config}}")
    list(JOIN _orbit_sanitizers " " _orbit_test_flags)
    set(_orbit_test_link "")
    if(_orbit_test_flags AND CMAKE_EXE_LINKER_FLAGS MATCHES "(^| )-no-pie( |$)")
        set(_orbit_test_link "-no-pie")
    endif()
    add_test(NAME sdk_external
        COMMAND "${CMAKE_COMMAND}" "-Dbuild=${CMAKE_CURRENT_BINARY_DIR}"
            "-Dconfig=$<CONFIG>" "-Dgenerator=${CMAKE_GENERATOR}"
            "-Dsanitizers=${_orbit_test_flags}" "-Dtest_link=${_orbit_test_link}"
            "-Dcompiler=${CMAKE_CXX_COMPILER}" "-Dmake_program=${CMAKE_MAKE_PROGRAM}"
            -P "${CMAKE_CURRENT_LIST_DIR}/external.cmake")
    set_tests_properties(sdk_external PROPERTIES TIMEOUT 180)
endif()
