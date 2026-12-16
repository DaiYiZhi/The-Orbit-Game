#pragma once

// Small shared implementation for these three trusted examples. Each library
// exports one C entry point. All state belongs to a single world instance.
#include <orbit/mod.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstring>
#include <initializer_list>
#include <map>
#include <stdexcept>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

namespace example {
using Vec = std::array<double, 3>;
using Key = std::pair<std::string, uint64_t>;

inline const OrbitModBody* find(const OrbitModView& view, const char* id) {
    for (uint32_t i = 0; i < view.body_count; ++i)
        if (!std::strcmp(view.bodies[i].id, id)) return &view.bodies[i];
    return nullptr;
}

// Shared across this call only. A source body such as the Sun is looked up
// once even when the controller has thousands of active targets.
struct Batch {
    const OrbitModView& view;
    std::map<std::string_view, const OrbitModBody*> sources;

    const OrbitModBody* source(const char* id) {
        auto [it, added] = sources.emplace(id, nullptr);
        if (added) it->second = find(view, id);
        return it->second;
    }
};

inline bool output(OrbitModResult& result, std::initializer_list<double> values) {
    if (!result.values || result.capacity < values.size()) return false;
    std::copy(values.begin(), values.end(), result.values);
    result.count = static_cast<uint32_t>(values.size());
    return true;
}

inline bool emit(const OrbitModWriter* writer, const OrbitModBody& body, const char* channel,
                 uint32_t kind, double start, double end, const Vec& value,
                 const Vec* mass = nullptr) {
    if (!writer || !writer->emit ||
        !std::all_of(value.begin(), value.end(), [](double x) { return std::isfinite(x); }))
        return false;
    OrbitModInput input{};
    input.body_id = body.id;
    input.generation = body.generation;
    input.kind = kind;
    input.channel = channel;
    input.start_s = start;
    input.end_s = end;
    std::copy(value.begin(), value.end(), input.vector);
    if (mass) {
        input.has_mass = 1;
        std::copy(mass->begin(), mass->end(), input.mass_kg);
    }
    return writer->emit(writer->context, &input) == ORBIT_MOD_OK;
}

// Checkpoints store explicit scalars in little-endian order, without struct
// padding, object addresses, allocation order, or host-owned pointers.
struct Save {
    std::vector<uint8_t> bytes;
    void operator()(uint64_t& n) {
        for (int i = 0; i < 8; ++i) bytes.push_back(static_cast<uint8_t>(n >> (8*i)));
    }
    void operator()(double& x) {
        static_assert(sizeof(double) == sizeof(uint64_t));
        uint64_t n;
        std::memcpy(&n, &x, sizeof(n));
        (*this)(n);
    }
    void operator()(std::string& s) {
        uint64_t n = s.size();
        (*this)(n);
        bytes.insert(bytes.end(), s.begin(), s.end());
    }
};

struct Restore {
    const uint8_t* cursor;
    std::size_t left;
    void operator()(uint64_t& n) {
        if (left < 8) throw std::invalid_argument("Truncated mod state");
        n = 0;
        for (int i = 0; i < 8; ++i) n |= uint64_t(*cursor++) << (8*i);
        left -= 8;
    }
    void operator()(double& x) {
        uint64_t n;
        (*this)(n);
        std::memcpy(&x, &n, sizeof(n));
        if (!std::isfinite(x)) throw std::invalid_argument("Invalid mod state");
    }
    void operator()(std::string& s) {
        uint64_t n;
        (*this)(n);
        if (!n || n > left) throw std::invalid_argument("Invalid mod key");
        s.assign(reinterpret_cast<const char*>(cursor), n);
        cursor += n;
        left -= n;
        if (s.find('\0') != std::string::npos) throw std::invalid_argument("Invalid mod key");
    }
};

template<class Controller, uint32_t StateVersion=1>
struct Instance {
    std::map<Key, Controller> controllers;
    uint64_t controls{}, commits{}, sequence{};

    static void* create() noexcept {
        try { return new Instance; } catch (...) { return nullptr; }
    }
    static void destroy(void* raw) noexcept { delete static_cast<Instance*>(raw); }

    static int32_t command(void* raw, const OrbitModCommand* cmd, OrbitModResult* result) noexcept {
        try {
            if (!raw || !cmd || !cmd->verb || !cmd->body_id || !*cmd->body_id || !result ||
                !cmd->view || (cmd->view->body_count && !cmd->view->bodies) ||
                (cmd->arg_count && !cmd->args)) return ORBIT_MOD_INVALID;
            result->count = 0;
            const auto* body = find(*cmd->view, cmd->body_id);
            if (!body || body->generation != cmd->generation) return ORBIT_MOD_INVALID;
            for (uint32_t i = 0; i < cmd->arg_count; ++i)
                if (!std::isfinite(cmd->args[i])) return ORBIT_MOD_INVALID;
            auto& self = *static_cast<Instance*>(raw);
            const Key key{cmd->body_id, cmd->generation};
            const auto it = self.controllers.find(key);
            Controller next = it == self.controllers.end() ? Controller{} : it->second;
            const std::string_view verb = cmd->verb;
            if (verb == "status") {
                if (cmd->arg_count || !output(*result, {double(next.active(cmd->view->time_s)), double(self.controls),
                                                       double(self.commits)})) return ORBIT_MOD_INVALID;
                return ORBIT_MOD_OK;
            }
            if (!next.update(verb, *cmd, *body, *result, self.sequence + 1)) return ORBIT_MOD_INVALID;
            self.controllers.insert_or_assign(key, next);
            ++self.sequence;
            return ORBIT_MOD_OK;
        } catch (...) { return ORBIT_MOD_FAILED; }
    }

    static int32_t control(void* raw, const OrbitModView* view, const OrbitModWriter* writer) noexcept {
        try {
            if (!raw || !view || !(view->next_s > view->time_s) ||
                (view->body_count && !view->bodies)) return ORBIT_MOD_INVALID;
            auto& self = *static_cast<Instance*>(raw);
            Batch batch{*view, {}};
            std::size_t present=0;
            for (uint32_t i = 0; !self.controllers.empty() && i < view->body_count; ++i) {
                const auto& body = view->bodies[i];
                const auto it = self.controllers.find({body.id, body.generation});
                present += it != self.controllers.end();
                if (it != self.controllers.end() && it->second.enabled &&
                    !it->second.step(batch, body, writer)) return ORBIT_MOD_FAILED;
            }
            if (present != self.controllers.size()) {
                std::map<std::string_view, uint64_t> live;
                for (uint32_t i=0;i<view->body_count;++i)
                    live.emplace(view->bodies[i].id,view->bodies[i].generation);
                for (auto it=self.controllers.begin();it!=self.controllers.end();) {
                    const auto found=live.find(it->first.first);
                    if (found==live.end() || found->second!=it->first.second) it=self.controllers.erase(it);
                    else ++it;
                }
            }
            ++self.controls;
            return ORBIT_MOD_OK;
        } catch (...) { return ORBIT_MOD_FAILED; }
    }

    static int32_t committed(void* raw, const OrbitModReceipt* receipt) noexcept {
        if (!raw || !receipt || !std::isfinite(receipt->time_s)) return ORBIT_MOD_INVALID;
        auto& self = *static_cast<Instance*>(raw);
        ++self.commits;
        return ORBIT_MOD_OK;
    }

    static int32_t save(void* raw, uint8_t* bytes, uint32_t capacity, uint32_t* size) noexcept {
        try {
            if (!raw || !size) return ORBIT_MOD_INVALID;
            auto& self = *static_cast<Instance*>(raw);
            Save out;
            out(self.controls);
            out(self.commits);
            out(self.sequence);
            uint64_t count = self.controllers.size();
            out(count);
            for (auto& [key, state] : self.controllers) {
                auto [id, generation] = key;
                out(id);
                out(generation);
                out(state.enabled);
                state.pack(out);
                if (out.bytes.size() > ORBIT_MOD_MAX_STATE_BYTES) return ORBIT_MOD_FAILED;
            }
            *size = static_cast<uint32_t>(out.bytes.size());
            if (!bytes && !capacity) return ORBIT_MOD_OK;
            if (!bytes || capacity < *size) return ORBIT_MOD_INVALID;
            std::memcpy(bytes, out.bytes.data(), *size);
            return ORBIT_MOD_OK;
        } catch (...) { return ORBIT_MOD_FAILED; }
    }

    static int32_t restore(void* raw, const uint8_t* bytes, uint32_t size) noexcept {
        try {
            if (!raw || !bytes || size > ORBIT_MOD_MAX_STATE_BYTES) return ORBIT_MOD_INVALID;
            Instance candidate;
            Restore read{bytes, size};
            read(candidate.controls);
            read(candidate.commits);
            read(candidate.sequence);
            uint64_t count;
            read(count);
            for (uint64_t i = 0; i < count; ++i) {
                Key key;
                read(key.first);
                read(key.second);
                Controller state{};
                read(state.enabled);
                state.pack(read);
                if (state.enabled > 1 || !candidate.controllers.emplace(key, state).second)
                    return ORBIT_MOD_INVALID;
            }
            if (read.left) return ORBIT_MOD_INVALID;
            *static_cast<Instance*>(raw) = std::move(candidate);
            return ORBIT_MOD_OK;
        } catch (...) { return ORBIT_MOD_INVALID; }
    }

    static const OrbitModApi* api(const char* id, uint32_t abi, uint32_t size) {
        static const OrbitModApi table{ORBIT_MOD_ABI_VERSION, sizeof(OrbitModApi), StateVersion, id,
            create, destroy, command, control, committed, save, restore};
        return abi == ORBIT_MOD_ABI_VERSION && size >= sizeof(OrbitModApi) ? &table : nullptr;
    }
};
} // namespace example
