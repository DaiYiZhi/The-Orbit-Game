#include <orbit/host.hpp>
#include <cmath>
#include <filesystem>
#include <iostream>
#include <stdexcept>

namespace {
void near(double actual, double expected) {
    if (!(std::abs(actual - expected) < 1.e-9)) throw std::runtime_error("unexpected sample");
}
int exercise(const std::filesystem::path& package) {
    auto info = orbit::Host::inspect_controllers({package});
    if (info.size()!=1 || info.front().id!="breeze" || info.front().digest.size()!=64)
        throw std::runtime_error("unexpected package metadata");
    orbit::Host host;
    host.load({package});
    if (host.controllers().at(0).digest != info.front().digest)
        throw std::runtime_error("package changed after inspection");
    orbit::BodySpec body;
    body.id = "sample";
    body.inertial_mass_kg = 2.;
    auto target = host.spawn_many({body}).front();
    host.command("breeze", "set", target, {4.});
    host.advance_to(.5);
    near(host.state().rows.at(0)[3], 1.);
    auto branch = orbit::Host::fork(host.checkpoint());
    host.command("breeze", "stop", target);
    host.advance_to(1.);
    branch.advance_to(1.);
    near(host.state().rows.at(0)[0], .75);
    near(host.state().rows.at(0)[3], 1.);
    near(branch.state().rows.at(0)[0], 1.);
    near(branch.state().rows.at(0)[3], 2.);
    near(branch.command("breeze", "status", branch.handle("sample")).at(1), 4.);
    std::cout << "BREEZE_OK x=0.75 m  branch_x=1 m\n";
    return 0;
}
} // namespace

#ifdef _WIN32
int wmain(int argc, wchar_t** argv) {
#else
int main(int argc, char** argv) {
#endif
    if (argc != 2) return 2;
    try { return exercise(argv[1]); }
    catch (const std::exception& error) { std::cerr << error.what() << '\n'; return 1; }
}
