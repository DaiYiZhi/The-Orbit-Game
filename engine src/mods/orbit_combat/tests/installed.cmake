string(RANDOM LENGTH 12 nonce)
set(sdk "${build}/combat-api-${nonce} 飞行")
foreach(component IN ITEMS Game OrbitCombat)
    execute_process(COMMAND "${CMAKE_COMMAND}" --install "${build}" --prefix "${sdk}" --component "${component}"
        OUTPUT_QUIET COMMAND_ERROR_IS_FATAL ANY)
endforeach()
execute_process(COMMAND "${test}" "${sdk}/mods" COMMAND_ERROR_IS_FATAL ANY)
