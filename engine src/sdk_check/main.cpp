// Offline checker. No Host instance or controller callback is needed.
#include <orbit/host.hpp>

#include <iomanip>
#include <iostream>
#include <limits>
#include <stdexcept>

namespace {
using Path = std::filesystem::path;
using Strings = std::vector<std::string>;
constexpr char usage[] =
    "Usage: orbit_mod_check [--json] [--manifest-only] [--] DIR [DIR ...]\n"
    "Pass one ABI v1 controller directory per argument, including all dependencies.\n"
    "Static inspection only. No controller code runs.\n"
    "  --manifest-only  Check manifests and dependency order before compilation.\n"
    "  --json           Emit one UTF-8 JSON object, including on validation failure.\n";

std::string quote(const std::string& input) {
    std::string result="\"";
    constexpr char hex[]="0123456789abcdef";
    for (unsigned char c : input) {
        if (c<32 || c==127) {
            result+="\\u00";
            result+=hex[c>>4];
            result+=hex[c&15];
        } else {
            if (c=='"' || c=='\\') result+='\\';
            result+=static_cast<char>(c);
        }
    }
    return result+'"';
}

std::string names(const Strings& values, bool json) {
    std::string result;
    for (const auto& v:values) {
        if (!result.empty()) result+=", ";
        result+=json ? quote(v) : v;
    }
    if (json) return "["+result+"]";
    return result.empty() ? "-" : result;
}

void report(const std::vector<orbit::ControllerInfo>& controllers, bool json, bool manifests) {
    if (json) {
        std::cout << std::setprecision(std::numeric_limits<double>::max_digits10)
                  << "{\"schema\":\"orbit.controller-check.v1\",\"ok\":true,\"executed\":false,"
                  << "\"manifest_only\":" << (manifests?"true":"false") << ",\"controllers\":[";
    } else {
        std::cout << "Static controller check passed. No package code was executed.\n"
                  << (manifests ? "Manifest-only mode. Native files were not opened.\n" :
                      "Hashed manifest and native file. ABI exports are not verified.\n")
                  << "Dependency order (" << controllers.size() << "):\n";
    }
    std::size_t index=0;
    for (const auto& item:controllers) {
        if (json) {
            if (index++) std::cout << ',';
            std::cout << "{\"id\":" << quote(item.id) << ",\"version\":" << quote(item.version)
                      << ",\"host_api\":" << item.host_api << ",\"state_version\":" << item.state_version
                      << ",\"period_s\":" << item.period_s << ",\"prediction\":" << quote(item.prediction)
                      << ",\"platform\":" << quote(item.platform) << ",\"entry\":" << quote(item.entry)
                      << ",\"dependencies\":" << names(item.dependencies,true)
                      << ",\"requires\":" << names(item.services,true)
                      << ",\"requests\":" << names(item.capabilities,true)
                      << ",\"commands\":" << names(item.commands,true)
                      << ",\"package_sha256\":" << (manifests ? "null" : quote(item.digest)) << '}';
        } else {
            std::cout << ++index << ". " << item.id << ' ' << item.version << "  [" << item.platform << "]\n"
                      << "   Host ABI " << item.host_api << ", state " << item.state_version
                      << ", every " << item.period_s << " s, prediction " << item.prediction << '\n'
                      << "   Entry: " << item.entry << "\n   Dependencies: " << names(item.dependencies,false)
                      << "\n   Required services: " << names(item.services,false)
                      << "\n   Requested capabilities: " << names(item.capabilities,false)
                      << "\n   Commands: " << names(item.commands,false) << '\n';
            if (!manifests) std::cout << "   Package SHA-256: " << item.digest << '\n';
        }
    }
    if (json) std::cout << "]}\n";
}
} // namespace

#ifdef _WIN32
int wmain(int argc, wchar_t** argv) {
#else
int main(int argc, char** argv) {
#endif
    bool json=false, manifests=false, options=true;
    std::vector<Path> dirs;
    int failure=2;
    try {
        for (int i=1; i<argc; ++i) {
            const Path path(argv[i]);
            const auto arg=path.u8string();
            if (options && arg=="--") options=false;
            else if (options && arg=="--json") json=true;
            else if (options && arg=="--manifest-only") manifests=true;
            else if (options && (arg=="--help" || arg=="-h")) {
                std::cout << usage;
                return 0;
            } else if (options && !arg.empty() && arg.front()=='-') {
                throw std::invalid_argument("Unknown flag: "+arg);
            } else dirs.push_back(path);
        }
        if (dirs.empty()) throw std::invalid_argument("Expected at least one controller directory");
        failure=1;
        report(orbit::Host::inspect_controllers(dirs,manifests),json,manifests);
        return 0;
    } catch (const std::exception& e) {
        if (json) std::cout << "{\"schema\":\"orbit.controller-check.v1\",\"ok\":false,"
                               "\"executed\":false,\"error\":" << quote(e.what()) << "}\n";
        else {
            std::cerr << "Controller check failed: " << e.what() << '\n';
            if (failure==2) std::cerr << usage;
        }
        return failure;
    }
}
