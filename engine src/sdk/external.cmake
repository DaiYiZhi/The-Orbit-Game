cmake_minimum_required(VERSION 3.20)
# Configure a genuinely external consumer. This script uses only the installed
# package and copied template, including when checking expected rejections.
string(RANDOM LENGTH 12 nonce)
set(root "${build}/external-${nonce} 候选")
set(sdk "${root}/Moved SDK")
set(src "${root}/External project")
set(bin "${root}/External build")
set(mods "${root}/My extensions")
set(pkg "${sdk}/lib/cmake/orbit_engine")

execute_process(COMMAND "${CMAKE_COMMAND}" --install "${build}" --config "${config}"
    --prefix "${root}/origin" OUTPUT_QUIET COMMAND_ERROR_IS_FATAL ANY)
# The client must be able to run without a neighboring application, Godot
# project, server, existing mod, profile or Jolt worker.
file(MAKE_DIRECTORY "${sdk}")
file(COPY "${root}/origin/include" "${root}/origin/lib" DESTINATION "${sdk}")
file(COPY "${root}/origin/share/orbit_engine/sdk" DESTINATION "${sdk}/share/orbit_engine")
if(WIN32)
    file(COPY "${root}/origin/bin/" DESTINATION "${sdk}/bin" FILES_MATCHING PATTERN "*.dll")
    set(ENV{PATH} "${sdk}/bin;$ENV{PATH}")
else()
    unset(ENV{LD_LIBRARY_PATH})
endif()
file(COPY "${sdk}/share/orbit_engine/sdk/template/" DESTINATION "${src}")
file(RENAME "${root}/origin" "${root}/unused-install")
set(configure "${CMAKE_COMMAND}" -S "${src}" -B "${bin}" -G "${generator}"
    "-Dorbit_engine_DIR=${pkg}" "-DCMAKE_CXX_COMPILER=${compiler}"
    "-DCMAKE_MAKE_PROGRAM=${make_program}" "-DCMAKE_BUILD_TYPE=${config}"
    "-DCMAKE_CXX_FLAGS=${sanitizers}" "-DCMAKE_EXE_LINKER_FLAGS=${test_link}"
    -DCMAKE_FIND_USE_PACKAGE_REGISTRY=OFF -DCMAKE_FIND_USE_SYSTEM_PACKAGE_REGISTRY=OFF)
execute_process(COMMAND ${configure} COMMAND_ERROR_IS_FATAL ANY)
execute_process(COMMAND "${CMAKE_COMMAND}" --build "${bin}" --config "${config}"
    COMMAND_ERROR_IS_FATAL ANY)
execute_process(COMMAND "${CMAKE_COMMAND}" --install "${bin}" --config "${config}"
    --prefix "${mods}" COMMAND_ERROR_IS_FATAL ANY)
foreach(path IN ITEMS mods/breeze/mod.json frontend/mods/breeze/frontend/mod.json
                      frontend/mods/breeze/frontend/main.gd)
    if(NOT EXISTS "${mods}/${path}")
        message(FATAL_ERROR "External install omitted ${path}")
    endif()
endforeach()
file(READ "${bin}/smoke-${config}.txt" smoke)
execute_process(COMMAND "${smoke}" "${mods}/mods/breeze" WORKING_DIRECTORY "${root}"
    TIMEOUT 15 OUTPUT_VARIABLE output COMMAND_ERROR_IS_FATAL ANY)
if(NOT output MATCHES "BREEZE_OK")
    message(FATAL_ERROR "External smoke did not verify the plugin")
endif()
message(STATUS "Independent consumer: ${output}")

function(reject file old new expected)
    file(READ "${src}/${file}" original)
    string(REPLACE "${old}" "${new}" changed "${original}")
    if(original STREQUAL changed)
        message(FATAL_ERROR "Negative SDK fixture missing '${old}'")
    endif()
    file(WRITE "${src}/${file}" "${changed}")
    execute_process(COMMAND ${configure} RESULT_VARIABLE rc OUTPUT_VARIABLE out ERROR_VARIABLE err)
    file(WRITE "${src}/${file}" "${original}")
    if(rc EQUAL 0 OR NOT "${out}\n${err}" MATCHES "${expected}")
        message(FATAL_ERROR "Expected '${expected}' for '${old}', got ${rc}\n${out}\n${err}")
    endif()
endfunction()

reject(mod.json "breeze.set" "other.set" "outside")
reject(mod.json "breeze.set" "breeze.stop" "duplicate commands")
reject(mod.json "force.add" "world.admin" "unknown capability")
reject(mod.json "force.add" "mass.write" "requires 'force.add'")
reject(mod.json "backend/windows-x86_64/" "../windows-x86_64/" "invalid backend path")
reject(mod.json "host_api\": 1" "host_api\": 7" "invalid host_api")
reject(mod.json "0.25" "-0.25" "invalid prediction")
reject(mod.json "1.0.0" "01.0.0" "version must be")
reject(mod.json "dependencies\": []" "dependencies\": [\"breeze\"]" "cannot depend on itself")
reject(frontend/mod.json "main.gd" "../main.gd" "frontend must match")

# A backend-only install must not implicitly bundle an existing frontend.
execute_process(COMMAND ${configure} -DBREEZE_FRONTEND=OFF COMMAND_ERROR_IS_FATAL ANY)
execute_process(COMMAND "${CMAKE_COMMAND}" --build "${bin}" --config "${config}"
    COMMAND_ERROR_IS_FATAL ANY)
execute_process(COMMAND "${CMAKE_COMMAND}" --install "${bin}" --config "${config}"
    --prefix "${root}/headless" COMMAND_ERROR_IS_FATAL ANY)
if(EXISTS "${root}/headless/frontend")
    message(FATAL_ERROR "Headless mod installation unexpectedly contains a frontend")
endif()
execute_process(COMMAND "${smoke}" "${root}/headless/mods/breeze" WORKING_DIRECTORY "${root}"
    TIMEOUT 15 COMMAND_ERROR_IS_FATAL ANY)
