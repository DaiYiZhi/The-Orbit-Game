string(RANDOM LENGTH 12 nonce)
set(stage "${build}/stage-${nonce}")
execute_process(COMMAND "${CMAKE_COMMAND}" --install "${build}" --prefix "${stage}" --component OrbitCombat
    COMMAND_ERROR_IS_FATAL ANY)
file(MAKE_DIRECTORY "${build}/packages")
execute_process(COMMAND "${CMAKE_COMMAND}" -E tar cf "${build}/packages/${name}.zip" --format=zip mods frontend
    WORKING_DIRECTORY "${stage}" COMMAND_ERROR_IS_FATAL ANY)
message(STATUS "OrbitCombat package: ${build}/packages/${name}.zip")
