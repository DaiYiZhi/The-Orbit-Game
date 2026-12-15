#pragma once

#include <orbit/mod.h>
#include <cstdint>
#include <filesystem>
#include <memory>
#include <string>
#include <vector>

namespace orbit::host_detail {

// Keep a Plugin alive until all instances created from its table are destroyed.
// Copies share the library handle but never an instance.
struct Plugin {
    std::string id, version, digest;
    std::vector<std::string> dependencies, commands, capabilities;
    double period_s{};
    std::uint32_t state_version{};
    bool (*passive)(const void*) = nullptr;

    const OrbitModApi& api() const { return *table_; }

private:
    std::shared_ptr<const OrbitModApi> table_;
    friend std::vector<Plugin> load_packages(const std::vector<std::filesystem::path>&);
};

// Load only explicitly selected trusted packages. Dependencies must also be
// selected. Resolve the complete graph and command namespace before dlopen.
std::vector<Plugin> load_packages(const std::vector<std::filesystem::path>& dirs);

} // namespace orbit::host_detail
