#pragma once
// Trusted, build-matched C++ applications sit above Host. They can replace a
// whole scenario and use isolated worlds. Portable controllers use mod.h instead.
#include <orbit/host.hpp>

namespace orbit {
struct AppResult {
    std::string json, error;
    bool replaced=false;
};
struct Presentation {
    std::string name, tags; // UTF-8 display name and a complete JSON object
};
class Application {
public:
    virtual AppResult request(Host& host, const std::string& verb, const std::string& json,
                              bool paused) noexcept = 0;
    virtual Presentation describe(const std::string& body) const = 0;
    virtual bool permits(const std::string& command,const std::string& mod,
                         const std::string& verb,const std::string& body) const = 0;
    virtual void destroy() noexcept = 0;
protected:
    virtual ~Application()=default;
};
// Optional independent interface. Existing Application and AppResult layouts
// remain unchanged. The server owns framing, the application owns the bytes.
#define ORBIT_QUERY_BLOCKS_V1 1
class QueryBlocks {
public:
    // Passed by the host. A game built with the new headers does not have
    // to resolve any optional symbols when loaded by a v1 JSON-only server.
    using Sampler=decltype(&Host::sample_window);
    virtual AppResult block_query(Host&, const std::string& verb, const std::string& json,
                                  bool paused, std::string& bytes, Sampler) noexcept = 0;
protected:
    virtual ~QueryBlocks()=default;
};
// Optional services are passed when the application is loaded. A module
// built with the new SDK can still run on a host without these extensions.
class OrbitAdvance {
public:
    using Coast=decltype(&Host::coast_orbit_to);
    virtual void bind_orbit_advance(Coast) noexcept=0;
protected:
    virtual ~OrbitAdvance()=default;
};
struct AppContext {
    std::filesystem::path assets;
    WorldSpec defaults;
    std::vector<std::filesystem::path> controllers;
};
using AppFactory=Application*(*)(unsigned,const AppContext&) noexcept;
inline constexpr unsigned application_api=0x00060001;
std::shared_ptr<Application> load_application(const std::filesystem::path& dir,
                                             const WorldSpec& defaults,
                                             const std::vector<std::filesystem::path>& controllers);
} // namespace orbit
