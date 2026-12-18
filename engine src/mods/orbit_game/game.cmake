set(game_dir "${CMAKE_CURRENT_LIST_DIR}")
set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${game_dir}/sdk.lock.json" "${game_dir}/mod.json")
file(READ "${game_dir}/sdk.lock.json" game_lock)
file(READ "${game_dir}/mod.json" game_manifest)
string(JSON required_sdk GET "${game_lock}" engine)
string(JSON required_api GET "${game_lock}" application_api)
string(JSON supplied_api GET "${game_manifest}" application_api)
string(JSON addon_contract GET "${game_lock}" flight_addon)
string(JSON addon_api GET "${game_manifest}" flight_addon)
if(NOT addon_contract STREQUAL addon_api OR NOT addon_api EQUAL 1)
    message(FATAL_ERROR "Flight extension protocol mismatch")
endif()
string(JSON required_abi GET "${game_lock}" controller_abi)
string(JSON game_version GET "${game_manifest}" release)
string(JSON mod_version GET "${game_manifest}" version)
string(JSON ext_count LENGTH "${game_lock}" extensions)
string(JSON constraint_ext GET "${game_lock}" extensions 0)
string(JSON planner_ext GET "${game_lock}" extensions 1)
if(NOT ext_count EQUAL 2 OR NOT constraint_ext STREQUAL "orbit_constraints" OR NOT planner_ext STREQUAL "orbit_planner")
    message(FATAL_ERROR "Unsupported game extension set")
endif()
if(NOT required_sdk STREQUAL orbit_engine_VERSION OR NOT required_api STREQUAL supplied_api)
    message(FATAL_ERROR "Orbit SDK and application API must match sdk.lock.json")
endif()
# The combined project is versioned by the engine. A game-only update can
# still use the same exact SDK as the previous application release.
string(REGEX REPLACE "[.][0-9]+$" "" game_semver "${game_version}")
if(NOT game_version MATCHES "^[0-9]+[.][0-9]+[.][0-9]+[.][0-9]+$" OR
   NOT mod_version STREQUAL game_semver OR
   (PROJECT_NAME STREQUAL "orbit_game_plugin" AND NOT game_version STREQUAL PROJECT_VERSION))
    message(FATAL_ERROR "Application release and three-part Mod version must agree")
endif()
foreach(extension IN ITEMS "${constraint_ext}" "${planner_ext}")
    add_subdirectory("${game_dir}/../${extension}" "${CMAKE_CURRENT_BINARY_DIR}/${extension}")
    get_target_property(library_type "${extension}" TYPE)
    if(NOT library_type STREQUAL "STATIC_LIBRARY")
        message(FATAL_ERROR "OrbitGame requires the static extension ${extension}")
    endif()
    # Keep the standalone C++ extension sources discoverable in both the
    # desktop install and the Mod ZIP. No additional plugin loader is needed.
    install(DIRECTORY "${game_dir}/../${extension}/"
        DESTINATION "mods/orbit_game/extensions/${extension}" COMPONENT Game
        FILES_MATCHING PATTERN "CMakeLists.txt" PATTERN "*.cpp" PATTERN "*.hpp" PATTERN "README.md"
        PATTERN "CMakeFiles" EXCLUDE PATTERN "build" EXCLUDE)
endforeach()
set(game_dest "mods/orbit_game/backend/${orbit_platform}")
set(game_assets "${mods_dir}/orbit_game/assets")
add_library(game_logic STATIC "${game_dir}/backend/scenes.cpp" "${game_dir}/backend/plans.cpp"
    "${game_dir}/backend/forecast.cpp" "${game_dir}/backend/sketch.cpp")
target_include_directories(game_logic PUBLIC "${game_dir}/backend" "${jolt_headers}")
target_include_directories(game_logic PRIVATE "${propulsion_headers}")
find_package(Threads REQUIRED)
target_link_libraries(game_logic PUBLIC orbit::host ${planner_ext} ${constraint_ext} ${orbit_crypto} Threads::Threads)
if(ORBIT_BUILD_DIAGNOSTICS AND NOT WIN32)
    add_executable(test_journey "${game_dir}/../orbit_planner/exercise.cpp")
    target_link_libraries(test_journey PRIVATE game_logic)
endif()
add_library(orbit_game MODULE "${game_dir}/backend/application.cpp")
target_link_libraries(orbit_game PRIVATE game_logic)
target_compile_definitions(orbit_game PRIVATE ORBIT_BUILD_MOD)
target_compile_definitions(orbit_game PRIVATE ORBIT_REQUIRED_APP_API=${required_api})
target_compile_definitions(orbit_game PRIVATE ORBIT_REQUIRED_CONTROLLER_ABI=${required_abi})
foreach(target IN ITEMS game_logic orbit_game)
    target_compile_options(${target} PRIVATE "$<$<CXX_COMPILER_ID:GNU>:-fno-gnu-unique>")
    set_target_properties(${target} PROPERTIES POSITION_INDEPENDENT_CODE YES
        CXX_VISIBILITY_PRESET hidden VISIBILITY_INLINES_HIDDEN YES)
endforeach()
set_target_properties(orbit_game PROPERTIES LIBRARY_OUTPUT_DIRECTORY "${CMAKE_CURRENT_BINARY_DIR}/${game_dest}")
if(NOT WIN32)
    # Keep compiler-injected build prefixes out of standalone Mod archives.
    set_target_properties(orbit_game PROPERTIES INSTALL_RPATH "$ORIGIN/../../../../lib"
        INSTALL_REMOVE_ENVIRONMENT_RPATH TRUE)
endif()
if(WIN32)
    set_target_properties(orbit_game PROPERTIES PREFIX "" RUNTIME_OUTPUT_DIRECTORY "${CMAKE_CURRENT_BINARY_DIR}/${game_dest}")
endif()
configure_file("${game_dir}/mod.json" "${mods_dir}/orbit_game/mod.json" COPYONLY)
configure_file("${game_dir}/levels.json" "${game_assets}/levels/index.json" COPYONLY)
file(READ "${game_dir}/levels.json" game_index)
string(JSON level_count LENGTH "${game_index}" scenes)
math(EXPR level_last "${level_count}-1")
foreach(index RANGE ${level_last})
    string(JSON filename GET "${game_index}" scenes ${index})
    configure_file("${game_dir}/levels/${filename}" "${game_assets}/levels/${filename}" COPYONLY)
endforeach()
configure_file("${ORBIT_ENGINE_SOURCE_ROOT}/examples/levels/flight-day1.trk" "${game_assets}/levels/flight-day1.trk" COPYONLY)
foreach(body IN ITEMS earth moon)
    install(FILES "${ORBIT_ENGINE_SOURCE_ROOT}/resources/bodies/${body}/albedo.jpg"
        DESTINATION "frontend/mods/orbit_game/frontend/bodies/${body}" COMPONENT Game)
endforeach()
install(FILES "${ORBIT_ENGINE_SOURCE_ROOT}/resources/bodies/README.md"
    DESTINATION frontend/mods/orbit_game/frontend/bodies COMPONENT Game)
configure_file("${game_dir}/ships.json" "${game_assets}/ships/index.json" COPYONLY)
file(READ "${game_dir}/ships.json" ship_index)
string(JSON type_count LENGTH "${ship_index}" types)
math(EXPR type_last "${type_count}-1")
foreach(index RANGE ${type_last})
    string(JSON kind GET "${ship_index}" types ${index})
    if(NOT kind MATCHES "^[a-zA-Z0-9_-]+$")
        message(FATAL_ERROR "Unexpected ship type ID")
    endif()
    configure_file("${game_dir}/ships/${kind}/ship.json" "${game_assets}/ships/${kind}/ship.json" COPYONLY)
    if(EXISTS "${game_dir}/ships/${kind}/model.glb")
        install(FILES "${game_dir}/ships/${kind}/model.glb" DESTINATION "frontend/mods/orbit_game/frontend/ships/${kind}" COMPONENT Game)
    endif()
endforeach()
include("${game_dir}/shared_models.cmake")
foreach(kind IN LISTS shared_models)
    install(FILES "${ORBIT_ENGINE_SOURCE_ROOT}/resources/ships/${kind}/model.glb" DESTINATION "frontend/mods/orbit_game/frontend/ships/${kind}" COMPONENT Game)
endforeach()
install(TARGETS orbit_game LIBRARY DESTINATION "${game_dest}" COMPONENT Game)
file(GENERATE OUTPUT "${CMAKE_CURRENT_BINARY_DIR}/linked-extensions-$<CONFIG>.json"
    CONTENT "{\n  \"backend\": \"backend/${orbit_platform}/$<TARGET_FILE_NAME:orbit_game>\",\n  \"linkage\": \"static\",\n  \"extensions\": [\"${constraint_ext}\", \"${planner_ext}\"]\n}\n")
install(FILES "${CMAKE_CURRENT_BINARY_DIR}/linked-extensions-$<CONFIG>.json"
    DESTINATION mods/orbit_game RENAME linked-extensions.json COMPONENT Game)
install(FILES "${game_dir}/mod.json" "${game_dir}/sdk.lock.json" DESTINATION mods/orbit_game COMPONENT Game)
install(DIRECTORY "${game_assets}" DESTINATION mods/orbit_game COMPONENT Game)
install(DIRECTORY "${game_dir}/frontend" DESTINATION frontend/mods/orbit_game COMPONENT Game)

# Package the game without an engine, generic viewer or platform libraries.
add_custom_target(orbit_game_package
    COMMAND "${CMAKE_COMMAND}" "-Dbuild=${CMAKE_BINARY_DIR}" "-Dconfig=$<CONFIG>"
        "-Dname=OrbitGame-${game_version}-${orbit_platform}" "-Dsource=${game_dir}"
        -P "${game_dir}/package.cmake"
    DEPENDS orbit_game VERBATIM)
add_custom_target(orbit_game_source
    COMMAND "${CMAKE_COMMAND}" "-Dbuild=${CMAKE_BINARY_DIR}" "-Dsource=${game_dir}"
        "-Dassets=${ORBIT_ENGINE_SOURCE_ROOT}" "-Dname=OrbitGame-${game_version}-source"
        -P "${game_dir}/package.cmake"
    VERBATIM)
