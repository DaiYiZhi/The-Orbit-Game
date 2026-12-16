#include "../host/loader.hpp"

#include <array>
#include <cmath>
#include <cstdlib>
#include <filesystem>
#include <fstream>
#include <iterator>
#include <stdexcept>
#include <string>
#include <vector>

namespace {
namespace fs = std::filesystem;
using orbit::host_detail::load_packages;
using orbit::host_detail::Plugin;

void check(bool ok, const char* detail) {
    if (!ok) throw std::runtime_error(detail);
}

template<class Fn> void rejects(Fn fn) {
    try { fn(); }
    catch (const std::exception&) { return; }
    throw std::runtime_error("Malformed package unexpectedly admitted");
}

struct Temp {
    fs::path path;
    Temp() {
        std::string name = (fs::temp_directory_path() / "orbit loader 验证-XXXXXX").string();
        auto dir = ::mkdtemp(name.data());
        check(dir, "Cannot create temporary loader fixture");
        path = dir;
    }
    ~Temp() {
        std::error_code ignored;
        fs::remove_all(path, ignored);
    }
};

void rewrite(const fs::path& dir, const std::string& old, const std::string& value) {
    auto path = dir/"mod.json";
    std::ifstream source(path);
    std::string text(std::istreambuf_iterator<char>(source), {});
    const auto pos = text.find(old);
    check(pos != std::string::npos, "Manifest fixture changed");
    text.replace(pos, old.size(), value);
    std::ofstream out(path);
    out << text;
    check(static_cast<bool>(out), "Cannot write temporary loader fixture");
}

void packages(const fs::path& root) {
    const auto a = root/"attitude", p = root/"propulsion", s = root/"sunlight";
    check(load_packages({}).empty(), "An empty directory selection must work");
    const auto normal = load_packages({s,p,a});
    check(normal.size()==3 && normal[0].id=="attitude" && normal[1].id=="propulsion" &&
          normal[2].id=="sunlight", "Non-deterministic registration order");
    for (const auto& mod : normal) {
        check(mod.api().abi_version == 1 && mod.api().struct_size == sizeof(OrbitModApi) &&
              mod.api().state_version == mod.state_version && mod.api().id == mod.id &&
              mod.digest.size() == 64, "Invalid ABI or package identity");
    }
    rejects([&] { load_packages({s,s}); });
    Temp tmp;
    const auto sub = tmp.path/"sunlight";
    fs::copy(s, sub, fs::copy_options::recursive);
    check(load_packages({sub})[0].digest == normal[2].digest, "Digest depended on absolute path");
    const std::string dependencies = R"("dependencies": [])";
    rewrite(sub, dependencies, R"("dependencies": ["attitude"])");
    rejects([&] { load_packages({sub}); });
    const auto dependent = tmp.path/"attitude";
    fs::copy(a, dependent, fs::copy_options::recursive);
    rewrite(dependent, dependencies, R"("dependencies": ["sunlight"])");
    rejects([&] { load_packages({sub,dependent}); });
    auto changed = load_packages({sub,a});
    check(changed[1].digest != normal[2].digest, "Package identity omitted the manifest");
    rewrite(sub, R"("dependencies": ["attitude"])", dependencies);
    rewrite(sub, "sunlight.status", "sunlight.force");
    rejects([&] { load_packages({sub}); });
    fs::copy_file(s/"mod.json", sub/"mod.json", fs::copy_options::overwrite_existing);
    rewrite(sub, "world.read", "unauthorized");
    rejects([&] { load_packages({sub}); });
    rewrite(sub, "unauthorized", "world.read");
    rewrite(sub, "force.schedule.v1", "unknown.v2");
    rejects([&] { load_packages({sub}); });
    rewrite(sub, "unknown.v2", "force.schedule.v1");
    rewrite(sub, "host_api\": 1", "host_api\": 2");
    rejects([&] { load_packages({sub}); });
    rewrite(sub, "host_api\": 2", "host_api\": 1");
    rewrite(sub, "state_version\": 1", "state_version\": 2");
    rejects([&] { load_packages({sub}); });
    rewrite(sub, "state_version\": 2", "state_version\": 1");
    rewrite(sub, "backend/linux-x86_64/", "../");
    rejects([&] { load_packages({sub}); });
    fs::copy_file(s/"mod.json", sub/"mod.json", fs::copy_options::overwrite_existing);
    const auto so = sub/"backend/linux-x86_64/libsunlight.so";
    fs::remove(so);
    fs::create_symlink(fs::absolute(s/"backend/linux-x86_64/libsunlight.so"), so);
    rejects([&] { load_packages({sub}); });
    fs::remove(so);
    fs::copy_file(p/"backend/linux-x86_64/libpropulsion.so", so);
    rejects([&] { load_packages({sub}); });
    const auto wrong = tmp.path/"wrong";
    fs::rename(sub, wrong);
    rejects([&] { load_packages({wrong}); });
}

struct Instance {
    Plugin plugin;
    void* self;
    explicit Instance(const fs::path& dir) : plugin(load_packages({dir}).at(0)),
                                             self(plugin.api().create()) {
        check(self, "Could not create a plugin instance");
    }
    ~Instance() { plugin.api().destroy(self); }
    std::vector<uint8_t> snapshot() {
        uint32_t size{};
        check(!plugin.api().save(self, nullptr, 0, &size) && size, "Missing checkpoint");
        std::vector<uint8_t> data(size);
        check(!plugin.api().save(self, data.data(), size, &size), "Cannot save plugin");
        return data;
    }
};

struct Output {
    double force{}, torque{}, rate{};
    int count{};
    static int32_t record(void* raw, const OrbitModInput* cmd) {
        auto& self = *static_cast<Output*>(raw);
        ++self.count;
        if (cmd->kind == ORBIT_MOD_FORCE) self.force += cmd->vector[0];
        if (cmd->kind == ORBIT_MOD_TORQUE) self.torque += cmd->vector[2];
        if (cmd->has_mass) self.rate = cmd->mass_kg[1];
        return 0;
    }
};

void check_callbacks(const fs::path& root) {
    Instance light(root/"sunlight"), engine(root/"propulsion"), control(root/"attitude");
    OrbitModBody bodies[2]{};
    auto& body = bodies[0];
    body.id = "one";
    body.mass_kg = 1000;
    body.row[0] = 149597870700.;
    body.orientation_xyzw[3] = 1.;
    body.generation = 1;
    bodies[1].id = "sun";
    bodies[1].generation = 2;
    OrbitModRotation ratings[2]{};
    OrbitModRotationView extended{{0., 1., bodies, 2, 12},ratings};
    auto& view=extended.base;
    double values[10]{};
    auto request = [&](Instance& mod, const char* verb, std::vector<double> args, bool ok=true) {
        OrbitModCommand cmd{verb,body.id,body.generation,args.data(),uint32_t(args.size()),&view};
        OrbitModResult reply{values,10,0};
        check((mod.plugin.api().command(mod.self,&cmd,&reply) == 0) == ok, "Unexpected mod command result");
        return reply.count;
    };
    const auto initial = light.snapshot();
    request(light,"enable",{2.,3.});
    request(engine,"preview",{10000.,0.,0.,10.,999.,20.},false);
    request(engine,"preview",{1000.,0.,0.,1000./9.80665,900.,2.});
    const double stale = values[0];
    check(request(engine,"status",{})==3 && values[0]==0., "A preview armed the controller");
    ++view.revision;
    request(engine,"confirm",{stale,1.},false);
    check(request(engine,"preview",{1000.,0.,0.,1000./9.80665,900.,2.})==2 &&
          std::abs(values[1] - 998.) < 1.e-11, "Incorrect burn budget");
    const double token = values[0];
    request(engine,"confirm",{token,0.},false);
    request(engine,"confirm",{token,1.});
    request(engine,"confirm",{token,1.},false);
    request(engine,"preview",{1000.,0.,0.,1000./9.80665,1.,2.},false);
    request(control,"hold",{0.,0.,std::sin(.2),std::cos(.2),2.,1.},false);
    body.rotational = 1;
    request(control,"hold",{0.,0.,std::sin(.2),std::cos(.2),2.,1.});
    Output output;
    OrbitModWriter writer{&output,Output::record};
    for (auto mod : {&light,&engine,&control}) {
        check(!mod->plugin.api().on_control(mod->self,&view,&writer), "Controller failed");
        OrbitModReceipt receipt{1.,nullptr,0};
        check(!mod->plugin.api().after_commit(mod->self,&receipt), "Receipt failed");
        check(request(*mod,"status",{})==3 && values[0]==1 && values[1]==1 && values[2]==1,
              "Independent state counters differ");
        auto state = mod->snapshot();
        Instance branch(root/mod->plugin.id);
        check(!branch.plugin.api().restore(branch.self,state.data(),uint32_t(state.size())) &&
              branch.snapshot()==state, "Non-deterministic state round trip");
        check(branch.plugin.api().restore(branch.self,state.data(),uint32_t(state.size()-1)) &&
              branch.snapshot()==state, "Failed restore changed the instance");
    }
    check(output.count==3 && std::abs(output.force-1006.)<1.e-10 &&
          std::abs(output.torque-.8)<1.e-10 && std::abs(output.rate+1.)<1.e-10,
          "Wrong controller outputs");
    view.time_s = 1.;
    view.next_s = 2.;
    body.mass_kg = 999.;
    check(!engine.plugin.api().on_control(engine.self,&view,&writer) && output.count==4,
          "Multi-period burn stopped early");
    view.time_s = 2.;
    view.next_s = 3.;
    body.mass_kg = 998.;
    check(!engine.plugin.api().on_control(engine.self,&view,&writer) &&
          request(engine,"status",{})==3 && values[0]==0. && output.count==4, "Burn exceeded its stop");
    ++body.generation;
    check(!light.plugin.api().on_control(light.self,&view,&writer) && output.count==4,
          "A stale generation controlled its successor");
    check(!light.plugin.api().restore(light.self,initial.data(),uint32_t(initial.size())) &&
          light.snapshot()==initial, "Initial state restore failed");
}
} // namespace

int main(int argc, char** argv) {
    check(argc==2, "Expected the directory of built mods");
    packages(argv[1]);
    check_callbacks(argv[1]);
}
