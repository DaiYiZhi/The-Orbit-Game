// One world, one target, one inertial X force. Only C types cross the ABI.
#include <orbit/mod.h>

#include <cmath>
#include <cstring>
#include <new>

namespace {
struct Breeze {
    char id[129]{};
    uint64_t generation{};
    double force{};
};

void* create() noexcept { return new (std::nothrow) Breeze; }
void destroy(void* raw) noexcept { delete static_cast<Breeze*>(raw); }

int32_t command(void* raw, const OrbitModCommand* cmd, OrbitModResult* out) noexcept {
    auto& state = *static_cast<Breeze*>(raw);
    const bool same = cmd->generation == state.generation && !std::strcmp(cmd->body_id, state.id);
    out->count = 0;
    if (!std::strcmp(cmd->verb, "status") && !cmd->arg_count && out->capacity >= 2) {
        out->values[0] = same && state.force != 0.;
        out->values[1] = same ? state.force : 0.;
        out->count = 2;
    } else if (!std::strcmp(cmd->verb, "stop") && !cmd->arg_count && same) {
        state = {};
    } else if (!std::strcmp(cmd->verb, "set") && cmd->arg_count == 1 &&
               std::isfinite(cmd->args[0]) && std::strlen(cmd->body_id) < sizeof(state.id)) {
        state = {};
        std::memcpy(state.id, cmd->body_id, std::strlen(cmd->body_id));
        state.generation = cmd->generation;
        state.force = cmd->args[0];
    } else {
        return ORBIT_MOD_INVALID;
    }
    return ORBIT_MOD_OK;
}

int32_t control(void* raw, const OrbitModView* view, const OrbitModWriter* writer) noexcept {
    const auto& state = *static_cast<Breeze*>(raw);
    if (state.force == 0.) return ORBIT_MOD_OK;
    for (uint32_t i=0; i<view->body_count; ++i) {
        const auto& b = view->bodies[i];
        if (state.generation != b.generation || std::strcmp(b.id, state.id)) continue;
        OrbitModInput load{};
        load.body_id = b.id;
        load.generation = b.generation;
        load.channel = "wind";
        load.kind = ORBIT_MOD_FORCE;
        load.start_s = view->time_s;
        load.end_s = view->next_s;
        load.vector[0] = state.force;
        return writer->emit(writer->context, &load);
    }
    return ORBIT_MOD_OK;
}

int32_t commit(void*, const OrbitModReceipt*) noexcept { return ORBIT_MOD_OK; }

// Exact bytes for this state_version, without struct padding or pointers.
// Both supported platforms have little-endian IEEE-754 doubles.
constexpr uint32_t state_size = sizeof(Breeze::id) + sizeof(uint64_t) + sizeof(double);
int32_t save(void* raw, uint8_t* data, uint32_t capacity, uint32_t* size) noexcept {
    const auto& state = *static_cast<Breeze*>(raw);
    *size = state_size;
    if (!data && !capacity) return ORBIT_MOD_OK;
    if (!data || capacity < state_size) return ORBIT_MOD_INVALID;
    std::memcpy(data, state.id, sizeof(state.id));
    std::memcpy(data + sizeof(state.id), &state.generation, sizeof(state.generation));
    std::memcpy(data + sizeof(state.id) + sizeof(state.generation), &state.force, sizeof(state.force));
    return ORBIT_MOD_OK;
}
int32_t restore(void* raw, const uint8_t* data, uint32_t size) noexcept {
    if (!data || size != state_size) return ORBIT_MOD_INVALID;
    Breeze state;
    std::memcpy(state.id, data, sizeof(state.id));
    std::memcpy(&state.generation, data + sizeof(state.id), sizeof(state.generation));
    std::memcpy(&state.force, data + sizeof(state.id) + sizeof(state.generation), sizeof(state.force));
    if (state.id[sizeof(state.id)-1] || !std::isfinite(state.force)) return ORBIT_MOD_INVALID;
    *static_cast<Breeze*>(raw) = state;
    return ORBIT_MOD_OK;
}
} // namespace

extern "C" ORBIT_MOD_EXPORT const OrbitModApi* orbit_mod_get_api(uint32_t version, uint32_t size) {
    static const OrbitModApi table{ORBIT_MOD_ABI_VERSION, sizeof(OrbitModApi), 1, "breeze",
        create, destroy, command, control, commit, save, restore};
    return version == ORBIT_MOD_ABI_VERSION && size >= sizeof(table) ? &table : nullptr;
}
