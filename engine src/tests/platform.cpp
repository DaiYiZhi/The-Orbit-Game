// MinGW-w64 integration smoke. Invoke with the selected mods directory and
// the native JoltConsumer.exe. The failure case relaunches this test binary.
#include <orbit/host.hpp>

#include <windows.h>
#include <fcntl.h>
#include <io.h>
#include <cmath>
#include <cstdio>
#include <cwchar>
#include <iostream>
#include <stdexcept>
#include <string>

namespace {
using namespace orbit;
using Path = std::filesystem::path;

void check(bool ok, const char* message) {
    if (!ok) throw std::runtime_error(message);
}

template<class Fn>
void rejects(Fn fn, const char* message) {
    try { fn(); } catch (const std::exception&) { return; }
    throw std::runtime_error(message);
}

BodySpec ball(const std::string& id, double x, double vx) {
    BodySpec b;
    b.id=id;
    b.radius_m=.5;
    b.position_m[0]=x;
    b.velocity_m_s[0]=vx;
    return b;
}

void exercise_host(const Path& mods, const Path& jolt) {
    WorldSpec spec;
    spec.contacts=true;
    spec.jolt_executable=jolt;
    Host host(spec);
    rejects([&]{host.load({mods/L"missing-orbit-fixture"});}, "Missing package accepted");
    check(host.mods().empty(), "Failed package load published a mod");
    host.load({mods/L"sunlight",mods/L"propulsion",mods/L"attitude"});
    check(host.mods().size()==3, "Expected three native modules");
    auto ship=ball("ship",0.,0.);
    ship.position_m[1]=100.;
    ship.inertial_mass_kg=1000.;
    ship.inertia_kg_m2=Tensor{1.,1.,1.,0.,0.,0.};
    const auto handles=host.spawn_many({ship,ball("left",-2.,1.),ball("right",2.,-1.)});
    const auto h=handles.at(0);
    host.command("sunlight","force",h,{0.,100.,0.});
    host.command("attitude","hold",h,{0.,0.,std::sin(.25),std::cos(.25),2.,1.});
    const auto before=host.revision();
    rejects([&]{host.command("propulsion","preview",h,{1000.,0.,0.,1000./9.80665,999.,3.});},
            "Overdraw accepted");
    check(host.revision()==before && host.state().mass_kg[0]==1000., "Overdraw changed live data");
    const auto receipt=host.command("propulsion","preview",h,{1000.,0.,0.,1000./9.80665,900.,3.});
    check(std::abs(receipt.at(1)-997.)<1e-10,"Incorrect predicted mass");
    rejects([&]{host.command("propulsion","confirm",h,{receipt.at(0),0.});}, "Unconfirmed input accepted");
    host.command("propulsion","confirm",h,{receipt.at(0),1.});
    rejects([&]{host.command("propulsion","confirm",h,{receipt.at(0),1.});}, "Reused preview token");
    host.step_ticks(10);
    const auto state=host.state();
    check(std::abs(state.mass_kg[0]-999.5)<1e-9 && state.rows[0][3]>0 && state.rows[0][4]>0 &&
          state.angular_velocity_rad_s[0][2]>0, "Controller output missing");
    auto branch=Host::fork(host.checkpoint());
    rejects([&]{branch.command("sunlight","disable",h);}, "Cross-world handle accepted");
    branch.step_ticks(30);
    check(host.time_s()==.5 && branch.time_s()==2., "Fork changed the original world");
    host.step_ticks(30);
    const auto a=host.state(), b=branch.state();
    check(a.rows==b.rows && a.orientations_xyzw==b.orientations_xyzw && a.mass_kg==b.mass_kg &&
          std::abs(a.mass_kg[0]-998.)<1e-9, "Fork diverged after restoration");
    const auto hits=host.events(0,"contact.begin");
    check(hits.size()==1 && std::abs(hits[0].time_s-1.5)<1e-6 &&
          hits[0].bodies==std::vector<std::string>{"left","right"}, "Invalid Jolt contact history");
    host.remove_many({handles[1]});
    const auto replacement=host.spawn_many({ball("left",20.,0.)}).at(0);
    check(replacement.generation>handles[1].generation, "Reused retired generation");
    rejects([&]{host.remove_many({handles[1]});}, "Retired handle accepted");
}

void interrupted_query() {
    std::wstring executable(32768,L'\0');
    const auto length=GetModuleFileNameW(nullptr,executable.data(),static_cast<DWORD>(executable.size()));
    check(length && length<executable.size(),"Cannot locate rollback fixture executable");
    executable.resize(length);
    WorldSpec spec;
    spec.contacts=true;
    spec.jolt_executable=executable;
    World broken(spec,{ball("a",0.,1.),ball("b",4.,-1.)});
    broken.schedule_many({Impulse{"a",.05,{.2,0.,0.},.5}});
    const auto before=broken.state();
    rejects([&]{broken.step_ticks();},"Truncated contact reply accepted");
    const auto after=broken.state();
    check(after.time_s==0. && after.rows==before.rows && after.mass_kg==before.mass_kg &&
          broken.events().empty(),"Failed Jolt query committed state");
}

// The exact SI byte sequence and digest used by the Linux nbody suite.
struct Fixture {
    Path path;
    Fixture() {
        const std::string header =
            R"({"schema":"the_orbit_game.trajectory_rails.v2","version":2,"frame_count":3,"body_count":1,)"
            R"("sample_dt_seconds":2,"t_start_seconds":0,"t_end_seconds":3,"duration_seconds":3,)"
            R"("interpolation":"hermite-v1","units":{"position":"m","velocity":"m/s","radius":"m",)"
            R"("time":"s","mass":"kg"},"frame":"ECLIPJ2000","observer":"SSB","abcorr":"NONE",)"
            R"("epoch":"2000-01-01T12:00:00 TDB","et_start_seconds_tdb":0,"source":{},)"
            R"("bodies":[{"body_id":"primary","mass_kg":12345678901,"radius":1}]})";
        const auto size=static_cast<std::uint32_t>(header.size());
        const double values[]{100,20,0,6,-2,0, 120,16,0,18,-2,0, 145,14,0,33,-2,0};
        std::string bytes("TOG_TRK2");
        bytes.append(reinterpret_cast<const char*>(&size),sizeof(size));
        bytes.append(header);
        bytes.append(reinterpret_cast<const char*>(values),sizeof(values));
        std::wstring dir(32768,L'\0');
        const auto n=GetTempPathW(static_cast<DWORD>(dir.size()),dir.data());
        check(n && n<dir.size(),"Cannot resolve Windows temporary directory");
        dir.resize(n);
        path=Path(dir)/(L"orbit \u8f68\u9053 "+std::to_wstring(GetCurrentProcessId())+L" "+
                        std::to_wstring(GetTickCount64())+L".trk");
        HANDLE file=CreateFileW(path.c_str(),GENERIC_WRITE,0,nullptr,CREATE_NEW,FILE_ATTRIBUTE_TEMPORARY,nullptr);
        check(file!=INVALID_HANDLE_VALUE,"Cannot create Unicode Rail fixture");
        DWORD written=0;
        const BOOL ok=WriteFile(file,bytes.data(),static_cast<DWORD>(bytes.size()),&written,nullptr);
        if (!CloseHandle(file) || !ok || written!=bytes.size()) {
            DeleteFileW(path.c_str());
            throw std::runtime_error("Cannot write temporary Rail fixture");
        }
    }
    Fixture(const Fixture&)=delete;
    Fixture& operator=(const Fixture&)=delete;
    ~Fixture() { DeleteFileW(path.c_str()); }
};

void pure_rail() {
    const Fixture fixture;
    WorldSpec spec;
    spec.mode=Mode::Rail;
    spec.rail_path=fixture.path;
    spec.rail_sha256="4e8bc7c704a607371be3e9a6189e0f5f6a0ac99d4ac8259e2e977a413a51d6bb";
    World world(spec);
    world.advance_to(2.5);
    check(world.state().rows.at(0)==Row{130.625,15.,0.,24.75,-2.,0.},"Invalid shortened Hermite interval");
    const auto progress=world.advance_to(20.);
    check(progress.coverage_end && progress.time_s==3.,"Rail coverage exceeded");
    spec.rail_sha256.front()='0';
    rejects([&]{World invalid(spec);},"Corrupt Rail digest accepted");
}

void binary_orbit() {
    constexpr double g=6.67430e-11;
    BodySpec a=ball("a",-.5,0.), b=ball("b",.5,0.);
    a.gravity_mass_kg=b.gravity_mass_kg=.5/g;
    a.inertial_mass_kg=b.inertial_mass_kg=a.gravity_mass_kg;
    a.velocity_m_s[1]=-.5;
    b.velocity_m_s[1]=.5;
    World world({}, {a,b});
    world.advance_to(std::acos(-1.)/2);
    const auto s=world.state();
    check(std::abs(s.rows[0][1]+.5)<1e-10 && std::abs(s.rows[1][3]+.5)<1e-10,
          "Finite-mass binary orbit disagrees with analytic motion");
}
} // namespace

int wmain(int argc,wchar_t** argv) {
    if (argc==2 && !std::wcscmp(argv[1],L"--flight-frames")) {
        _setmode(_fileno(stdin),_O_BINARY);
        _setmode(_fileno(stdout),_O_BINARY);
        std::cout.write("TOG_FLT1",8).flush();
        char header[12];
        std::cin.read(header,sizeof(header));
        return 0;
    }
    try {
        check(argc==3,"Usage: test_platform.exe MOD_DIRECTORY JOLT_EXECUTABLE");
        binary_orbit();
        pure_rail();
        exercise_host(argv[1],argv[2]);
        interrupted_query();
        std::cout<<"PASS Windows binary orbit, Unicode Rail, three mods, Jolt, fork, rollback and handles\n";
        return 0;
    } catch (const std::exception& error) {
        std::cerr<<"Windows integration failed: "<<error.what()<<'\n';
        return 1;
    }
}
