#include "loader.hpp"
#include <orbit/application.hpp>
#include "rail_metadata.h"

#ifdef _WIN32
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#include "sha256.hpp"
#else
#include <openssl/evp.h>
#include <dlfcn.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>
#endif

#include <algorithm>
#include <array>
#include <cerrno>
#include <cmath>
#include <cstring>
#include <limits>
#include <map>
#include <mutex>
#include <set>
#include <stdexcept>
#include <system_error>
#include <utility>

namespace orbit::host_detail {
namespace {
using the_orbit_game_rail::Json;
using the_orbit_game_rail::JsonParser;
using Strings = std::vector<std::string>;

void require(bool ok, const std::string& message) {
    if (!ok) throw std::invalid_argument(message);
}

bool identifier(const std::string& id) {
    return !id.empty() && id.size() <= 96 && id.front() >= 'a' && id.front() <= 'z' &&
           id.back() != '.' && id.find("..") == std::string::npos &&
           id.find_first_not_of("abcdefghijklmnopqrstuvwxyz0123456789_-.") == std::string::npos;
}

bool version(const std::string& v) {
    if (v.empty() || v.size() > 32 || v.find_first_not_of("0123456789.") != std::string::npos ||
        std::count(v.begin(), v.end(), '.') != 2) return false;
    for (std::size_t begin = 0; ; ) {
        const auto end = v.find('.', begin);
        const auto part = v.substr(begin, end - begin);
        if (part.empty() || (part.size() > 1 && part[0] == '0')) return false;
        if (end == std::string::npos) return true;
        begin = end + 1;
    }
}

Strings names(const Json& root, const std::string& field) {
    const auto& values = root.at(field);
    require(values.kind == 'a' && values.array.size() <= 256, "Invalid mod " + field);
    Strings result;
    std::set<std::string> seen;
    for (const auto& item : values.array) {
        const auto& value = item.string();
        require(identifier(value) && seen.insert(value).second, "Invalid or duplicate mod " + field);
        result.push_back(value);
    }
    return result;
}

// The selected root and each component below it must be ordinary files
// or directories. Pin the module while resolving the graph and using its ABI.
#ifdef _WIN32
using FileId = std::pair<DWORD, std::uint64_t>;

struct File {
    struct Closed {
        void operator()(void* f) const noexcept { ::CloseHandle(f); }
    };
    std::unique_ptr<void,Closed> handle;
    std::filesystem::path path;
    BY_HANDLE_FILE_INFORMATION info{};

    explicit File(const std::filesystem::path& target, bool directory = true) {
        // std::filesystem::absolute in MinGW can prepend the current drive
        // to a verbatim Win32 path returned by GetFinalPathNameByHandleW.
        const auto absolute = target.native().rfind(L"\\\\?\\",0)==0 ?
                              target : std::filesystem::absolute(target);
        // Open reparse points themselves so a junction cannot redirect any
        // of the manifest's components. Deny deletion until loading finishes.
        auto raw = ::CreateFileW(absolute.c_str(), directory ? FILE_READ_ATTRIBUTES : GENERIC_READ,
            directory ? FILE_SHARE_READ | FILE_SHARE_WRITE : FILE_SHARE_READ, nullptr, OPEN_EXISTING,
            FILE_FLAG_OPEN_REPARSE_POINT | (directory ? FILE_FLAG_BACKUP_SEMANTICS : 0), nullptr);
        require(raw != INVALID_HANDLE_VALUE, "Cannot open trusted mod component");
        handle.reset(raw);
        require(::GetFileType(raw) == FILE_TYPE_DISK && ::GetFileInformationByHandle(raw, &info) &&
                !(info.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) &&
                bool(info.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) == directory,
                "Invalid mod file type or reparse point");
        // Resolve the caller-selected parent only once. Subsequent opens
        // and LoadLibraryExW use a fully qualified UTF-16 path.
        const auto size = ::GetFinalPathNameByHandleW(raw, nullptr, 0, FILE_NAME_NORMALIZED);
        require(size && size <= 32768, "Cannot resolve mod path");
        std::wstring name(size, L'\0');
        const auto count = ::GetFinalPathNameByHandleW(raw, name.data(), size, FILE_NAME_NORMALIZED);
        require(count && count < size, "Mod path changed during resolution");
        name.resize(count);
        path = std::move(name);
    }
    File(const File& parent, const std::string& name, bool directory = false)
        : File(parent.path/std::filesystem::u8path(name),directory) {}
    FileId identity() const {
        return {info.dwVolumeSerialNumber, std::uint64_t(info.nFileIndexHigh)<<32 | info.nFileIndexLow};
    }
    std::size_t length(std::size_t limit) const {
        const auto n = std::uint64_t(info.nFileSizeHigh)<<32 | info.nFileSizeLow;
        require(n && n <= limit, "Invalid mod file or size");
        return static_cast<std::size_t>(n);
    }
    void read(void* data, std::size_t n) const {
        auto* ptr = static_cast<char*>(data);
        while (n) {
            DWORD got = 0;
            require(::ReadFile(handle.get(), ptr, static_cast<DWORD>(n), &got, nullptr) && got,
                    "Truncated mod file");
            n -= got;
            ptr += got;
        }
    }
};
#else
using FileId = std::pair<dev_t,ino_t>;
struct File {
    int fd;
    explicit File(const std::filesystem::path& path) : File(AT_FDCWD,path.string(),true) {}
    File(const File& parent, const std::string& name, bool directory = false)
        : File(parent.fd, name, directory) {}
    File(int parent, const std::string& name, bool directory = false)
        : fd(::openat(parent, name.c_str(), O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC |
                      (directory ? O_DIRECTORY : 0))) {
        require(fd >= 0, "Cannot open mod component: " + name);
    }
    ~File() { ::close(fd); }
    File(const File&) = delete;
    File& operator=(const File&) = delete;

    FileId identity() const {
        struct stat s{};
        require(!::fstat(fd, &s), "Cannot inspect mod file");
        return {s.st_dev,s.st_ino};
    }

    std::size_t length(std::size_t limit) const {
        struct stat s{};
        require(!::fstat(fd, &s) && S_ISREG(s.st_mode) && s.st_size > 0 &&
                static_cast<std::uint64_t>(s.st_size) <= limit, "Invalid mod file or size");
        return static_cast<std::size_t>(s.st_size);
    }
    void read(void* data, std::size_t n) const {
        auto p = static_cast<char*>(data);
        while (n) {
            const auto got = ::read(fd, p, n);
            if (got < 0 && errno == EINTR) continue;
            require(got > 0, "Truncated mod file");
            p += got;
            n -= got;
        }
    }
};
#endif

std::string digest(const std::string& manifest, const File& library) {
#ifdef _WIN32
    orbit::platform::Sha256 sha;
    const auto update = [&](const void* data, std::size_t n) { sha.update(data,n); };
#else
    std::unique_ptr<EVP_MD_CTX, decltype(&EVP_MD_CTX_free)> ctx(EVP_MD_CTX_new(), EVP_MD_CTX_free);
    require(ctx && EVP_DigestInit_ex(ctx.get(), EVP_sha256(), nullptr) == 1, "SHA-256 unavailable");
    const auto update = [&](const void* data, std::size_t n) {
        require(EVP_DigestUpdate(ctx.get(),data,n) == 1, "Mod hashing failed");
    };
#endif
    // A raw NUL is invalid in JSON and separates the two byte strings.
    update(manifest.c_str(), manifest.size()+1);
    std::array<unsigned char, 65536> data;
    for (auto left = library.length(512u * 1024u * 1024u); left; ) {
        const auto n = std::min(left, data.size());
        library.read(data.data(), n);
        update(data.data(), n);
        left -= n;
    }
#ifdef _WIN32
    return sha.finish();
#else
    unsigned length = 0;
    require(EVP_DigestFinal_ex(ctx.get(), data.data(), &length) == 1 && length == 32, "Mod hashing failed");
    constexpr char digits[] = "0123456789abcdef";
    std::string result;
    for (unsigned i = 0; i < length; ++i) {
        result += digits[data[i] >> 4];
        result += digits[data[i] & 15];
    }
    return result;
#endif
}

struct Package {
    Plugin plugin;
    std::shared_ptr<File> file;
#ifdef _WIN32
    std::vector<std::shared_ptr<File>> directories;
#endif
};

Package inspect(const std::filesystem::path& path, bool application=false, bool manifest_only=false) {
    const auto dir = path.lexically_normal();
    const auto selected = dir.has_filename() ? dir : dir.parent_path();
    const auto name = selected.filename().u8string();
    require(!dir.empty() && dir.native().find('\0') == std::filesystem::path::string_type::npos &&
            identifier(name), "Invalid mod directory");
    auto root = std::make_shared<File>(selected);
    File description(*root, "mod.json");
    std::string bytes(description.length(64u*1024u), '\0');
    description.read(bytes.data(), bytes.size());
    const auto manifest = JsonParser(bytes).parse();
    Package result;
    auto& p = result.plugin;
    p.id = manifest.at("id").string();
    p.version = manifest.at("version").string();
    require(p.id == name && version(p.version), "Mod ID or version mismatch");
    if (application) {
        require(manifest.at("kind").string()=="application" &&
                manifest.at("application_api").numeric()==application_api,"Wrong application interface");
    } else {
        require(!manifest.object.count("kind") || manifest.at("kind").string()!="application",
                "Application packages are not ABI v1 controllers");
        const auto& api = manifest.at("host_api");
        const auto& state = manifest.at("state_version");
        require(api.integer && api.number == ORBIT_MOD_ABI_VERSION,
                "Expected host_api " + std::to_string(ORBIT_MOD_ABI_VERSION));
        require(state.integer && state.number >= 1 && state.number <= UINT32_MAX,
                "Expected a positive uint32 state_version");
        p.host_api = ORBIT_MOD_ABI_VERSION;
        p.state_version = static_cast<std::uint32_t>(state.number);
        p.period_s = manifest.at("clock").at("period_s").numeric();
        require(p.period_s>=1e-5 && p.period_s<=1e9,"clock.period_s outside [1e-5, 1e9]");
        p.prediction = manifest.at("prediction").string();
        require(p.prediction == "simulate", "Expected prediction policy simulate");
        p.commands = names(manifest, "commands");
        for (const auto& command : p.commands) {
            const auto prefix = p.id + ".";
            require(command.compare(0, prefix.size(), prefix) == 0 &&
                    identifier(command.substr(prefix.size())), "Expected command prefix " + prefix + " for " + command);
        }
        p.dependencies = names(manifest, "dependencies");
        p.capabilities = names(manifest, "requests");
        const std::set<std::string> grants{"world.read", "force.add", "torque.add", "impulse.add", "mass.write"};
        const std::set<std::string> services{"state.relative.v1", "state.attitude.v1", "state.rotation.v1", "force.schedule.v1",
                                             "torque.schedule.v1", "impulse.schedule.v1", "mass.schedule.v1"};
        for (const auto& cap : p.capabilities) require(grants.count(cap), "Unknown mod capability: " + cap);
        p.services = names(manifest, "requires");
        for (const auto& need : p.services) {
            require(services.count(need), "Unavailable mod dependency: " + need);
            const auto kind = need.substr(0, need.find('.'));
            const std::string capability = kind == "state" ? "world.read" :
                                           kind == "mass" ? "mass.write" : kind + ".add";
            require(std::find(p.capabilities.begin(), p.capabilities.end(), capability) != p.capabilities.end(),
                    "Service " + need + " requires capability " + capability);
        }
    }
#ifdef _WIN32
    const std::string target = "windows-x86_64";
    const auto library = p.id + ".dll";
#else
    const std::string target = "linux-x86_64";
    const auto library = "lib" + p.id + ".so";
#endif
    p.platform = target;
    const auto& backend_map = manifest.at("backend");
    require(backend_map.object.count(target), "Missing backend declaration for " + target);
    p.entry = backend_map.at(target).string();
    const auto expected = "backend/" + target + "/" + library;
    require(p.entry == expected, "Expected backend entry " + expected);
    if (manifest_only) return result;
    auto backend = std::make_shared<File>(*root, "backend", true);
    auto platform = std::make_shared<File>(*backend, target, true);
    result.file = std::make_shared<File>(*platform, library);
#ifdef _WIN32
    result.directories = {root,backend,platform};
#endif
    p.digest = digest(bytes, *result.file);
    return result;
}

struct Library {
    std::shared_ptr<File> file;
#ifdef _WIN32
    HMODULE handle;
    explicit Library(std::shared_ptr<File> f) : file(std::move(f)) {
        // Avoid the working directory, PATH, and other packages' private
        // search directories. The application directory owns the C++ runtime.
        handle = ::LoadLibraryExW(file->path.c_str(), nullptr, LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR |
                                  LOAD_LIBRARY_SEARCH_APPLICATION_DIR | LOAD_LIBRARY_SEARCH_SYSTEM32);
        if (!handle) throw std::system_error(::GetLastError(),std::system_category(),"Cannot load native mod");
        try {
            std::wstring actual(32768,L'\0');
            const auto length = ::GetModuleFileNameW(handle,actual.data(),static_cast<DWORD>(actual.size()));
            require(length && length < actual.size(),"Cannot identify loaded mod");
            actual.resize(length);
            require(File(actual,false).identity()==file->identity(),"Loaded module differs from selected file");
        } catch (...) {
            ::FreeLibrary(handle);
            throw;
        }
    }
    ~Library() { ::FreeLibrary(handle); }
#else
    void* handle;
    explicit Library(std::shared_ptr<File> f) : file(std::move(f)) {
        const auto path = "/proc/self/fd/" + std::to_string(file->fd);
        handle = ::dlopen(path.c_str(), RTLD_NOW | RTLD_LOCAL);
        if (!handle) throw std::runtime_error(std::string("Cannot load native mod: ") + ::dlerror());
    }
    ~Library() { ::dlclose(handle); }
#endif
    Library(const Library&) = delete;
    Library& operator=(const Library&) = delete;
};

// glibc remembers the name passed to dlopen even for another handle to the
// same inode. Reopening via a different descriptor would leave a stale
// /proc/self/fd/N alias when one of several worlds releases its descriptor.
std::shared_ptr<Library> share_library(const Package& package) {
    static std::mutex lock;
    static std::map<FileId, std::weak_ptr<Library>> loaded;
    const std::lock_guard<std::mutex> guard(lock);
    for (auto it = loaded.begin(); it != loaded.end(); ) {
        if (it->second.expired()) it = loaded.erase(it);
        else ++it;
    }
    auto& entry = loaded[package.file->identity()];
    if (auto shared = entry.lock()) return shared;
    auto lib = std::make_shared<Library>(package.file);
    entry = lib;
    return lib;
}

std::shared_ptr<const OrbitModApi> bind(const Package& package) {
    const auto lib = share_library(package);
#ifdef _WIN32
    const auto symbol = ::GetProcAddress(lib->handle, "orbit_mod_get_api");
    OrbitModGetApi entry{};
    static_assert(sizeof(entry) == sizeof(symbol));
    std::memcpy(&entry,&symbol,sizeof(entry));
#else
    auto entry = reinterpret_cast<OrbitModGetApi>(::dlsym(lib->handle, "orbit_mod_get_api"));
#endif
    require(entry != nullptr, "Missing orbit_mod_get_api");
    const auto* api = entry(ORBIT_MOD_ABI_VERSION, sizeof(OrbitModApi));
    require(api && api->abi_version == ORBIT_MOD_ABI_VERSION && api->struct_size >= sizeof(OrbitModApi)
            && api->id && package.plugin.id == api->id && package.plugin.state_version == api->state_version
            && api->create && api->destroy && api->on_control && api->command && api->after_commit
            && api->save && api->restore, "Incompatible mod table: " + package.plugin.id);
    return {lib, api};
}
} // namespace

std::shared_ptr<Application> open_app(const std::filesystem::path& dir, const WorldSpec& spec,
                                      const std::vector<std::filesystem::path>& mods) {
    auto package=inspect(dir,true);
    auto library=share_library(package);
#ifdef _WIN32
    const auto symbol=::GetProcAddress(library->handle,"orbit_create_application");
    AppFactory factory{};
    static_assert(sizeof(factory)==sizeof(symbol));
    std::memcpy(&factory,&symbol,sizeof(factory));
#else
    auto factory=reinterpret_cast<AppFactory>(::dlsym(library->handle,"orbit_create_application"));
#endif
    require(factory,"Missing application factory");
    AppContext ctx{dir/"assets",spec,mods};
    auto* app=factory(application_api,ctx);
    require(app,"Application initialization failed");
    if (auto* extended=dynamic_cast<OrbitAdvance*>(app))
        extended->bind_orbit_advance(&Host::coast_orbit_to);
    return {app,[library](Application* a){a->destroy();}};
}

namespace {
// Inspection and trusted loading share validation, ordering and file pinning.
// Dynamic loading remains exclusively in load_packages, after every package
// and the complete graph have passed the static checks.
std::vector<Package> resolve(const std::vector<std::filesystem::path>& dirs, bool manifest_only) {
    require(dirs.size()<=64,"Select at most 64 controller packages");
    std::map<std::string, Package> packages;
    std::set<std::string> commands;
    for (const auto& dir : dirs) {
        Package package;
        try {
            package = inspect(dir,false,manifest_only);
        } catch (const std::exception& e) {
            std::string message = e.what();
            const auto pos = message.find("Rail");
            if (pos != message.npos) message.replace(pos,4,"controller");
            throw std::invalid_argument(dir.u8string()+": "+message);
        }
        const auto id = package.plugin.id;
        require(!packages.count(id), "Duplicate mod ID: " + id);
        for (const auto& command : package.plugin.commands)
            require(commands.insert(command).second, "Duplicate mod command: " + command);
        packages.emplace(id, std::move(package));
    }

    // Topological order with a lexical tie-breaker is independent of the
    // directory enumeration order and stable across restores.
    std::map<std::string, Strings> dependents;
    std::map<std::string, std::size_t> pending;
    std::set<std::string> ready;
    for (const auto& [id, pkg] : packages) {
        pending[id] = pkg.plugin.dependencies.size();
        if (!pending[id]) ready.insert(id);
        for (const auto& dep : pkg.plugin.dependencies) {
            require(packages.count(dep), "Missing dependency " + dep + " for " + id);
            dependents[dep].push_back(id);
        }
    }
    Strings order;
    while (!ready.empty()) {
        const auto id = *ready.begin();
        ready.erase(ready.begin());
        order.push_back(id);
        for (const auto& next : dependents[id])
            if (--pending[next] == 0) ready.insert(next);
    }
    if (order.size() != packages.size()) {
        // Every blocked node has at least one unresolved dependency. Follow
        // one path to the first repetition, omitting nodes upstream of the cycle.
        Strings path;
        auto id = std::find_if(pending.begin(),pending.end(),[](const auto& p){ return p.second!=0; })->first;
        for (;;) {
            const auto seen = std::find(path.begin(),path.end(),id);
            if (seen != path.end()) {
                std::string message = "Cycle in mod dependencies: ";
                for (auto it=seen; it!=path.end(); ++it) message += *it+" -> ";
                throw std::invalid_argument(message+id);
            }
            path.push_back(id);
            const auto& deps = packages.at(id).plugin.dependencies;
            id = *std::find_if(deps.begin(),deps.end(),[&](const auto& d){return pending.at(d)!=0;});
        }
    }
    std::vector<Package> result;
    result.reserve(order.size());
    for (const auto& id : order) result.push_back(std::move(packages.at(id)));
    return result;
}
} // namespace

std::vector<ControllerInfo> inspect_packages(const std::vector<std::filesystem::path>& dirs, bool manifest_only) {
    std::vector<ControllerInfo> result;
    for (auto& package : resolve(dirs,manifest_only)) result.emplace_back(std::move(package.plugin));
    return result;
}

std::vector<Plugin> load_packages(const std::vector<std::filesystem::path>& dirs) {
    auto packages = resolve(dirs,false);
    std::vector<Plugin> result;
    result.reserve(packages.size());
    for (auto& package : packages) {
        package.plugin.table_ = bind(package);
        const auto library=share_library(package);
#ifdef _WIN32
        auto idle=::GetProcAddress(library->handle,"orbit_mod_passive_v1");
        static_assert(sizeof(idle)==sizeof(package.plugin.passive));
        if (idle) std::memcpy(&package.plugin.passive,&idle,sizeof(idle));
#else
        package.plugin.passive=reinterpret_cast<bool(*)(const void*)>(
            ::dlsym(library->handle,"orbit_mod_passive_v1"));
#endif
        result.push_back(std::move(package.plugin));
    }
    return result;
}

} // namespace orbit::host_detail

namespace orbit {
std::vector<ControllerInfo> Host::inspect_controllers(
        const std::vector<std::filesystem::path>& dirs, bool manifest_only) {
    return host_detail::inspect_packages(dirs,manifest_only);
}

std::shared_ptr<Application> load_application(const std::filesystem::path& dir,
        const WorldSpec& spec, const std::vector<std::filesystem::path>& mods) {
    return host_detail::open_app(dir,spec,mods);
}
}
