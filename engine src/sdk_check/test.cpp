#include <orbit/host.hpp>

#include <cstdlib>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <stdexcept>

namespace {
namespace fs = std::filesystem;
using orbit::Host;
#define CHECK(x) do { if (!(x)) throw std::runtime_error(#x); } while (false)

struct Temporary {
    fs::path path;
    Temporary() {
        auto pattern=(fs::temp_directory_path()/"orbit sdk 检查-XXXXXX").string();
        CHECK(::mkdtemp(pattern.data()));
        path=pattern;
    }
    ~Temporary() {
        std::error_code ec;
        fs::remove_all(path,ec);
    }
};

void write(const fs::path& file, const std::string& bytes) {
    fs::create_directories(file.parent_path());
    std::ofstream output(file,std::ios::binary);
    output.exceptions(std::ios::badbit | std::ios::failbit);
    output << bytes;
    output.close();
}

void manifest(const fs::path& dir, std::string dep={}, std::string period="0.25") {
    const auto id=dir.filename().string();
    const auto deps=dep.empty() ? "[]" : "[\""+dep+"\"]";
    write(dir/"mod.json", "{\"id\":\""+id+"\",\"version\":\"1.0.0\",\"host_api\":1,\"state_version\":5,"
        "\"backend\":{\"linux-x86_64\":\"backend/linux-x86_64/lib"+id+".so\"},"
        "\"dependencies\":"+deps+",\"commands\":[\""+id+".status\"],"
        "\"requires\":[\"state.relative.v1\"],\"requests\":[\"world.read\"],"
        "\"prediction\":\"simulate\",\"clock\":{\"period_s\":"+period+"}}");
}

template<class Fn> void rejects(Fn fn, const std::string& detail) {
    try { fn(); }
    catch (const std::invalid_argument& e) {
        CHECK(std::string(e.what()).find(detail)!=std::string::npos);
        return;
    }
    throw std::runtime_error("Expected rejection: "+detail);
}

void static_check() {
    Temporary temp;
    const auto a=temp.path/"alpha", z=temp.path/"zulu";
    manifest(a,"zulu");
    rejects([&]{Host::inspect_controllers({a},true);},"Missing dependency zulu for alpha");
    manifest(z,"alpha");
    rejects([&]{Host::inspect_controllers({a,z},true);},"alpha -> zulu -> alpha");
    manifest(z,{},"0.000001");
    rejects([&]{Host::inspect_controllers({z},true);},"clock.period_s");
    manifest(z);
    const auto info=Host::inspect_controllers({a,z},true);
    CHECK(info.size()==2 && info[0].id=="zulu" && info[1].id=="alpha");
    CHECK(info[1].digest.empty() && info[1].dependencies.at(0)=="zulu");
    CHECK(info[1].host_api==1 && info[1].state_version==5 && info[1].period_s==.25);
    CHECK(info[1].services.at(0)=="state.relative.v1" && info[1].capabilities.at(0)=="world.read");
    rejects([&]{Host::inspect_controllers({z});},"zulu");
    // The placeholder cannot be dlopened. Fingerprinting this opaque file
    // must work without a platform loader, ABI probe, or factory invocation.
    const auto file=z/info[0].entry;
    write(file,"opaque sample");
    const auto first=Host::inspect_controllers({z}).front();
    CHECK(first.digest.size()==64 && first.entry=="backend/linux-x86_64/libzulu.so");
    write(file,"different bytes");
    CHECK(Host::inspect_controllers({z}).front().digest!=first.digest);
    fs::rename(file,file.string()+".real");
    fs::create_symlink(file.string()+".real",file);
    rejects([&]{Host::inspect_controllers({z});},"zulu");
    rejects([&]{Host::inspect_controllers(std::vector<fs::path>(65,z),true);},"64");
}

void trusted_examples(const fs::path& root) {
    const std::vector<fs::path> paths{root/"sunlight",root/"propulsion",root/"attitude"};
    const auto info=Host::inspect_controllers(paths);
    orbit::BodySpec probe;
    probe.id="probe";
    Host host({}, {probe});
    CHECK(host.controllers().empty());
    host.load(paths);
    auto active=host.controllers();
    CHECK(active.size()==3 && info.size()==3 && active.front().id=="attitude");
    for (std::size_t i=0; i<active.size(); ++i) {
        CHECK(info[i].digest==active[i].digest && info[i].commands==active[i].commands);
        CHECK(active[i].id==host.mods().at(i) && active[i].platform=="linux-x86_64");
    }
    active.front().id.clear();
    CHECK(host.controllers().front().id=="attitude");
    auto branch=Host::fork(host.checkpoint());
    host.disable("sunlight");
    CHECK(host.controllers().size()==2 && branch.controllers().size()==3);
}
} // namespace

int main(int argc,char** argv) {
    try {
        CHECK(argc==2);
        static_check();
        trusted_examples(argv[1]);
    } catch (const std::exception& e) {
        std::cerr << "Controller inspection failed: " << e.what() << '\n';
        return 1;
    }
}
