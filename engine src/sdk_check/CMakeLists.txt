add_executable(orbit_mod_check main.cpp)
target_link_libraries(orbit_mod_check PRIVATE orbit::host)
set_target_properties(orbit_mod_check PROPERTIES INSTALL_RPATH "$ORIGIN/../lib")
if(WIN32)
    target_link_options(orbit_mod_check PRIVATE -municode)
endif()
install(TARGETS orbit_mod_check RUNTIME DESTINATION bin)
install(FILES README.md DESTINATION share/orbit_engine/sdk_check)

if(ORBIT_BUILD_DIAGNOSTICS AND NOT WIN32)
    add_executable(test_controller_info test.cpp)
    target_link_libraries(test_controller_info PRIVATE orbit::host)
    add_dependencies(test_controller_info sunlight propulsion attitude orbit_mod_check)
    add_test(NAME controller_info COMMAND test_controller_info "${mods_dir}")
    add_test(NAME check_installed_layout COMMAND orbit_mod_check --json
        "${mods_dir}/sunlight" "${mods_dir}/attitude" "${mods_dir}/propulsion")
    set_tests_properties(check_installed_layout PROPERTIES PASS_REGULAR_EXPRESSION
        "attitude.status.*propulsion.status.*sunlight.status")
    add_test(NAME check_manifest_only COMMAND orbit_mod_check --manifest-only
        "${CMAKE_CURRENT_SOURCE_DIR}/../mods/sunlight")
    add_test(NAME check_duplicate_controller COMMAND orbit_mod_check --json
        "${mods_dir}/attitude" "${mods_dir}/attitude")
    set_tests_properties(check_duplicate_controller PROPERTIES WILL_FAIL TRUE)
endif()
