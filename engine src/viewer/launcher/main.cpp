// Installed, relocatable desktop entry point. The sandbox key travels only
// through an anonymous pipe and the environment of the Godot child.
#include "json.hpp"

#include <algorithm>
#include <chrono>
#include <cstdlib>
#include <cwchar>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <memory>
#include <stdexcept>
#include <string>
#include <thread>
#include <vector>

#ifdef _WIN32
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#else
#include <cerrno>
#include <csignal>
#include <fcntl.h>
#include <poll.h>
#include <sys/prctl.h>
#include <sys/wait.h>
#include <unistd.h>
#endif

namespace {
using namespace std::chrono_literals;
using Clock = std::chrono::steady_clock;
using Path = std::filesystem::path;
using Args = std::vector<Path>;
using Strings = std::vector<std::string>;

void require(bool valid, const char* message) {
    if (!valid) throw std::runtime_error(message);
}

struct Options {
    bool headless = false, self_test = false, contacts = true;
    bool use_profile = false;
    bool sandbox = false, connect = false;
    Strings applications;
    Path engine, godot, screenshot;
    Strings backends, frontends;
};

void add_package(Strings& list, const std::string& id) {
    require(!id.empty() && id.size()<=96 && id.front()>='a' && id.front()<='z' &&
            id.back()!='.' && id.find("..")==id.npos &&
            id.find_first_not_of("abcdefghijklmnopqrstuvwxyz0123456789_-.")==id.npos,
            "Expected a mod ID, not a path");
    require(list.size()<64 && std::find(list.begin(),list.end(),id)==list.end(),
            "Duplicate mod ID or too many packages");
    list.push_back(id);
}

viewer::Json read_json(const Path& path) {
    std::ifstream input(path,std::ios::binary|std::ios::ate);
    auto n=input.tellg();
    require(n>0 && n<=65536,"Missing or invalid package selection");
    std::string bytes(static_cast<std::size_t>(n),'\0');
    require(bool(input.seekg(0).read(bytes.data(),n)),"Truncated package selection");
    return viewer::JsonParser(bytes).parse();
}

// A separate installation can keep native controllers in the engine SDK,
// while application packages and their paired UI live next to the viewer.
Path backend_dir(const Path& root, const Path& engine, const std::string& id) {
    auto local=root/"mods"/id;
    if (root==engine || std::filesystem::exists(local)) return local;
    return engine/"mods"/id;
}

void select_profile(Options& options,const Path& root,const Path& engine) {
    const auto profile=root/((options.sandbox || !std::filesystem::exists(root/"profile.json"))?
                              "sandbox.json":"profile.json");
    if (!std::filesystem::exists(profile)) return;
    const auto config=read_json(profile);
    if (config.object.count("application")) {
        const auto& id=config.at("application").string();
        add_package(options.applications,id);
        if (!std::filesystem::is_regular_file(backend_dir(root,engine,id)/"mod.json") ||
            !std::filesystem::is_regular_file(root/"frontend"/"mods"/id/"frontend"/"mod.json")) {
            options.applications.clear();
            return;
        }
    }
    const auto& back=config.at("backend");
    const auto& front=config.at("frontend");
    require(back.kind=='a' && front.kind=='a',"Invalid profile.json");
    for (const auto& item:back.array) {
        add_package(options.backends,item.string());
        if (!std::filesystem::is_regular_file(backend_dir(root,engine,item.string())/"mod.json"))
            options.backends.pop_back();
    }
    for (const auto& item:front.array) {
        add_package(options.frontends,item.string());
        const auto file=root/"frontend"/"mods"/item.string()/"frontend"/"mod.json";
        if (!std::filesystem::is_regular_file(file)) { options.frontends.pop_back(); continue; }
        const auto manifest=read_json(file);
        for (const auto& dep:manifest.at("requires").array)
            if (std::find(options.backends.begin(),options.backends.end(),dep.string())==options.backends.end()) {
                options.frontends.pop_back();
                break;
            }
    }
}

Options parse(int argc, Path::value_type** argv) {
    Options options;
    bool empty = false;
    for (int i=1; i<argc; ++i) {
        const auto name = Path(argv[i]).u8string();
        if (name == "--empty") empty = true;
        else if (name=="--connect" && !options.connect) options.connect=true;
        else if (name=="--engine" && i+1<argc && options.engine.empty()) {
            const Path path(argv[++i]);
            require(!path.empty(),"Empty engine directory");
            options.engine=std::filesystem::absolute(path);
        }
        else if (name=="--sandbox") options.sandbox=true;
        else if (name=="--application" && i+1<argc && options.applications.empty())
            add_package(options.applications,Path(argv[++i]).u8string());
        else if (name == "--no-contacts") options.contacts = false;
        else if (name == "--headless") options.headless = true;
        else if (name == "--self-test") options.self_test = true;
        else if (name == "--screenshot" && i+1<argc) {
            options.screenshot = argv[++i];
            require(options.screenshot.is_absolute(), "Expected an absolute screenshot path");
        } else if (name == "--godot" && i+1<argc) {
            const Path value(argv[++i]);
            require(!value.empty(), "Empty Godot executable path");
            options.godot = std::filesystem::absolute(value);
        } else if ((name == "--backend" || name == "--frontend") && i+1<argc) {
            auto& list = name == "--backend" ? options.backends : options.frontends;
            const auto id = Path(argv[++i]).u8string();
            add_package(list,id);
        } else throw std::invalid_argument(
            "Usage: orbit [--engine ROOT | --connect] [--empty | --sandbox | --application ID --backend ID ... --frontend ID ...] [--no-contacts] "
            "[--headless] [--self-test] [--screenshot ABSOLUTE_PATH] [--godot EXE]");
    }
    if (options.connect) {
        require(options.engine.empty() && options.contacts && !options.sandbox &&
                options.applications.empty() && options.backends.empty() &&
                (!empty || options.frontends.empty()),"--connect accepts only frontend options");
    } else if (options.backends.empty() && options.frontends.empty() && options.applications.empty()) {
        require(!empty || !options.sandbox,"--empty cannot select a profile");
        options.use_profile=!empty;
    } else require(!empty && !options.sandbox, "Explicit selection cannot use --empty or --sandbox");
    return options;
}

struct Connection {
    std::string port, key, frontends;
};

#ifdef _WIN32
constexpr char suffix[] = ".exe";
volatile LONG interrupted = 0;
BOOL WINAPI stop(DWORD reason) {
    if (reason != CTRL_C_EVENT && reason != CTRL_BREAK_EVENT && reason != CTRL_CLOSE_EVENT) return FALSE;
    ::InterlockedExchange(&interrupted, 1);
    return TRUE;
}
bool stopping() { return ::InterlockedCompareExchange(&interrupted,0,0) != 0; }

Path bin_dir() {
    std::wstring path(32768,L'\0');
    const auto n = ::GetModuleFileNameW(nullptr,path.data(),static_cast<DWORD>(path.size()));
    require(n && n < path.size(),"Cannot identify launcher directory");
    path.resize(n);
    return Path(path).parent_path();
}

class Handle {
    HANDLE h_ = nullptr;
public:
    Handle() = default;
    explicit Handle(HANDLE h) : h_(h) {}
    ~Handle() { reset(); }
    Handle(const Handle&) = delete;
    Handle& operator=(const Handle&) = delete;
    HANDLE get() const { return h_; }
    void reset(HANDLE h = nullptr) {
        if (h_ && h_ != INVALID_HANDLE_VALUE) ::CloseHandle(h_);
        h_ = h;
    }
};

// The job owns only descendants of this invocation. Kill-on-close also
// covers a sudden launcher exit and an unresponsive Jolt subprocess.
struct Owner {
    Handle job{::CreateJobObjectW(nullptr,nullptr)};
    Owner() {
        ::SetConsoleCtrlHandler(stop,TRUE);
        JOBOBJECT_EXTENDED_LIMIT_INFORMATION limits{};
        limits.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
        require(job.get() && ::SetInformationJobObject(job.get(),JobObjectExtendedLimitInformation,
                                                        &limits,sizeof(limits)), "Cannot create child job");
    }
};

std::wstring command_line(const Args& args) {
    std::wstring line;
    for (const auto& value : args) {
        if (!line.empty()) line += L' ';
        line += L'"';
        std::size_t backslashes = 0;
        for (const wchar_t c : value.native()) {
            if (c == L'\\') { ++backslashes; continue; }
            line.append(c == L'"' ? backslashes*2+1 : backslashes,L'\\');
            line += c;
            backslashes = 0;
        }
        line.append(2*backslashes,L'\\');
        line += L'"';
    }
    return line;
}

std::wstring child_environment(const Connection* connection) {
    std::vector<std::wstring> entries;
    auto* env = ::GetEnvironmentStringsW();
    require(env != nullptr,"Cannot read environment");
    for (const wchar_t* p = env; *p; p += std::wcslen(p)+1) {
        if (_wcsnicmp(p,L"ORBIT_PORT=",11) && _wcsnicmp(p,L"ORBIT_KEY=",10) &&
            _wcsnicmp(p,L"ORBIT_FRONTEND=",15)) entries.emplace_back(p);
    }
    ::FreeEnvironmentStringsW(env);
    if (connection) {
        entries.emplace_back(L"ORBIT_PORT="+std::wstring(connection->port.begin(),connection->port.end()));
        entries.emplace_back(L"ORBIT_KEY="+std::wstring(connection->key.begin(),connection->key.end()));
        entries.emplace_back(L"ORBIT_FRONTEND="+std::wstring(connection->frontends.begin(),connection->frontends.end()));
    }
    std::sort(entries.begin(),entries.end(),[](const auto& a,const auto& b) {
        return ::CompareStringOrdinal(a.c_str(),-1,b.c_str(),-1,TRUE) == CSTR_LESS_THAN;
    });
    std::wstring result;
    for (const auto& entry:entries) result.append(entry).push_back(L'\0');
    result += L'\0';
    return result;
}

struct Child {
    Handle process, read_pipe;
    DWORD id = 0;
    Child(const Owner& owner, const Args& args, const Connection* connection = nullptr) {
        auto line = command_line(args);
        auto environment = child_environment(connection);
        STARTUPINFOEXW info{};
        info.StartupInfo.cb = sizeof(STARTUPINFOW);
        DWORD flags = CREATE_UNICODE_ENVIRONMENT | CREATE_SUSPENDED | CREATE_NEW_PROCESS_GROUP;
        Handle pipe_out, null;
        SIZE_T size = 0;
        std::vector<unsigned char> attributes;
        HANDLE inherited[2]{};
        if (!connection) {
            SECURITY_ATTRIBUTES security{sizeof(SECURITY_ATTRIBUTES),nullptr,TRUE};
            HANDLE reader = nullptr, writer = nullptr;
            require(::CreatePipe(&reader,&writer,&security,0), "Cannot create private readiness pipe");
            read_pipe.reset(reader);
            pipe_out.reset(writer);
            require(::SetHandleInformation(reader,HANDLE_FLAG_INHERIT,0), "Cannot restrict readiness pipe");
            null.reset(::CreateFileW(L"NUL",GENERIC_READ | GENERIC_WRITE,FILE_SHARE_READ | FILE_SHARE_WRITE,
                                     &security,OPEN_EXISTING,0,nullptr));
            require(null.get()!=INVALID_HANDLE_VALUE,"Cannot redirect server streams");
            info.StartupInfo.dwFlags = STARTF_USESTDHANDLES;
            info.StartupInfo.hStdInput = info.StartupInfo.hStdError = null.get();
            info.StartupInfo.hStdOutput = pipe_out.get();
            info.StartupInfo.cb = sizeof(info);
            flags |= EXTENDED_STARTUPINFO_PRESENT;
            inherited[0]=pipe_out.get();
            inherited[1]=null.get();
            ::InitializeProcThreadAttributeList(nullptr,1,0,&size);
            attributes.resize(size);
            info.lpAttributeList = reinterpret_cast<LPPROC_THREAD_ATTRIBUTE_LIST>(attributes.data());
            require(::InitializeProcThreadAttributeList(info.lpAttributeList,1,0,&size),
                    "Cannot prepare server handles");
            if (!::UpdateProcThreadAttribute(info.lpAttributeList,0,PROC_THREAD_ATTRIBUTE_HANDLE_LIST,
                                             inherited,sizeof(inherited),nullptr,nullptr)) {
                ::DeleteProcThreadAttributeList(info.lpAttributeList);
                throw std::runtime_error("Cannot restrict inherited handles");
            }
        }
        PROCESS_INFORMATION pi{};
        const auto ok = ::CreateProcessW(args.front().c_str(),line.data(),nullptr,nullptr,
                                        !connection,flags,environment.data(),nullptr,&info.StartupInfo,&pi);
        if (info.lpAttributeList) ::DeleteProcThreadAttributeList(info.lpAttributeList);
        require(ok,connection ? "Godot launch failed" : "Server launch failed");
        process.reset(pi.hProcess);
        Handle thread(pi.hThread);
        id=pi.dwProcessId;
        if (!::AssignProcessToJobObject(owner.job.get(),process.get()) ||
            ::ResumeThread(thread.get()) == static_cast<DWORD>(-1)) {
            ::TerminateProcess(process.get(),1);
            ::WaitForSingleObject(process.get(),2000);
            throw std::runtime_error("Cannot supervise child process");
        }
    }
    int status() const {
        if (::WaitForSingleObject(process.get(),0) == WAIT_TIMEOUT) return -1;
        DWORD code = 1;
        require(::GetExitCodeProcess(process.get(),&code),"Cannot read child status");
        return code == 0 ? 0 : 1;
    }
    bool read(char& c) const {
        DWORD pending = 0, n = 0;
        require(::PeekNamedPipe(read_pipe.get(),nullptr,0,nullptr,&pending,nullptr),"Server startup pipe closed");
        if (!pending) return false;
        require(::ReadFile(read_pipe.get(),&c,1,&n,nullptr) && n == 1,"Invalid server startup response");
        return true;
    }
    ~Child() {
        if (::WaitForSingleObject(process.get(),0) != WAIT_TIMEOUT) return;
        if (::GenerateConsoleCtrlEvent(CTRL_BREAK_EVENT,id) &&
            ::WaitForSingleObject(process.get(),2000) == WAIT_OBJECT_0) return;
        ::TerminateProcess(process.get(),1);
        ::WaitForSingleObject(process.get(),2000);
    }
};
#else
constexpr char suffix[] = "";
volatile std::sig_atomic_t interrupted = 0;
void stop(int) { interrupted = 1; }
bool stopping() { return interrupted != 0; }
Path bin_dir() { return std::filesystem::read_symlink("/proc/self/exe").parent_path(); }

struct Owner {
    Owner() {
        std::signal(SIGTERM,stop);
        std::signal(SIGINT,stop);
        std::signal(SIGHUP,stop);
    }
};

struct Child {
    int read_pipe = -1;
    pid_t pid = -1;
    int code = -1;
    Child(const Owner&, const Args& args, const Connection* connection = nullptr) {
        std::vector<char*> argv;
        for (const auto& a : args) argv.push_back(const_cast<char*>(a.c_str()));
        argv.push_back(nullptr);
        int fds[2]{-1,-1};
        if (!connection) require(::pipe2(fds,O_CLOEXEC | O_NONBLOCK) == 0, "Cannot create readiness pipe");
        const auto parent = ::getpid();
        pid = ::fork();
        if (pid == 0) {
            if (::prctl(PR_SET_PDEATHSIG,SIGKILL) || ::getppid() != parent || ::setpgid(0,0)) _exit(126);
            if (!connection) {
                if (::dup2(fds[1],STDOUT_FILENO) < 0 || ::fcntl(STDOUT_FILENO,F_SETFD,0) < 0) _exit(126);
                ::unsetenv("ORBIT_KEY");
                ::unsetenv("ORBIT_PORT");
                ::unsetenv("ORBIT_FRONTEND");
            } else if (::setenv("ORBIT_PORT",connection->port.c_str(),1) ||
                       ::setenv("ORBIT_KEY",connection->key.c_str(),1) ||
                       ::setenv("ORBIT_FRONTEND",connection->frontends.c_str(),1)) _exit(126);
            ::execv(argv[0],argv.data());
            _exit(127);
        }
        if (fds[1] >= 0) ::close(fds[1]);
        if (pid < 0) {
            if (fds[0] >= 0) ::close(fds[0]);
            throw std::runtime_error("Cannot fork child");
        }
        read_pipe = fds[0];
    }
    Child(const Child&) = delete;
    Child& operator=(const Child&) = delete;
    int status() {
        if (pid <= 0) return code;
        int state = 0;
        const auto result = ::waitpid(pid,&state,WNOHANG);
        if (!result || (result < 0 && errno == EINTR)) return -1;
        pid = -1;
        code = result > 0 && WIFEXITED(state) ? WEXITSTATUS(state) : 1;
        return code;
    }
    bool read(char& c) const {
        const auto n = ::read(read_pipe,&c,1);
        if (n == 1) return true;
        if (n < 0 && (errno == EINTR || errno == EAGAIN)) return false;
        throw std::runtime_error("Server startup pipe closed");
    }
    ~Child() {
        if (read_pipe >= 0) ::close(read_pipe);
        if (status() >= 0) return;
        ::kill(pid,SIGTERM);
        const auto deadline = Clock::now()+2s;
        while (Clock::now() < deadline) {
            if (status() >= 0) return;
            std::this_thread::sleep_for(10ms);
        }
        ::kill(pid,SIGKILL);
        while (::waitpid(pid,nullptr,0)<0 && errno==EINTR) {}
    }
};
#endif

bool read_private_pipe(char& c) {
#ifdef _WIN32
    const auto input=::GetStdHandle(STD_INPUT_HANDLE);
    require(input && ::GetFileType(input)==FILE_TYPE_PIPE,"--connect expects a private input pipe");
    DWORD n=0;
    if (::PeekNamedPipe(input,nullptr,0,nullptr,&n,nullptr)) {
        if (!n) return false;
    } else {
        // A POSIX pipe inherited through Wine supports ReadFile but not
        // PeekNamedPipe. Respect the same readiness deadline in this case.
        require(::GetLastError()==ERROR_NOT_SUPPORTED,"Readiness pipe closed");
        const auto state=::WaitForSingleObject(input,0);
        if (state==WAIT_TIMEOUT) return false;
        require(state==WAIT_OBJECT_0,"Readiness pipe unavailable");
    }
    require(::ReadFile(input,&c,1,&n,nullptr) && n==1,"Missing server readiness line");
#else
    require(!::isatty(STDIN_FILENO),"--connect expects a private input pipe");
    pollfd input{STDIN_FILENO,POLLIN,0};
    const int result=::poll(&input,1,0);
    if (!result || (result<0 && errno==EINTR)) return false;
    require(result>0 && ::read(STDIN_FILENO,&c,1)==1,"Missing server readiness line");
#endif
    return true;
}

Connection readiness(Child* server, const Strings& frontends) {
    const auto timeout = Clock::now()+12s;
    std::string line;
    while (!stopping() && Clock::now() < timeout && line.size() < 1024) {
        char c;
        if (server) {
            require(server->status() < 0,"Sandbox exited during startup");
            if (!server->read(c)) {
                std::this_thread::sleep_for(10ms);
                continue;
            }
        } else {
            // The parent provides a single private readiness line via stdin.
            // Never put the key on the command line, in a file or in an error.
            if (!read_private_pipe(c)) {
                std::this_thread::sleep_for(10ms);
                continue;
            }
        }
        if (c != '\n') {
            line += c;
            continue;
        }
        const auto data = viewer::JsonParser(line).parse();
        const auto& port = data.at("port");
        const auto& key = data.at("key").string();
        require(port.integer && port.numeric() > 0 && port.numeric() <= 65535 &&
                data.at("path").string() == "/flight" && data.at("protocol").string() == "orbit.sandbox.v1" &&
                key.size() == 64 && key.find_first_not_of("0123456789abcdef") == key.npos,
                "Invalid local server identity");
        Connection connection{std::to_string(static_cast<int>(port.number)),key,{}};
        for (const auto& id : frontends) {
            if (!connection.frontends.empty()) connection.frontends += ',';
            connection.frontends += id;
        }
        return connection;
    }
    throw std::runtime_error("Local server readiness timed out");
}

Path engine_root(const Options& options,const Path& root) {
    if (options.connect) return {};
    if (!options.engine.empty()) return options.engine;
    if (std::filesystem::is_regular_file(root/"bin"/("orbit_server"+std::string(suffix)))) return root;
#ifdef _WIN32
    const auto value=::_wgetenv(L"ORBIT_ENGINE_ROOT");
#else
    const auto value=::getenv("ORBIT_ENGINE_ROOT");
#endif
    if (value && *value) return std::filesystem::absolute(Path(value));
    throw std::runtime_error("OrbitViewer needs --engine ROOT, ORBIT_ENGINE_ROOT or --connect");
}

int run(Options options) {
    const auto root=bin_dir();
    const auto engine=engine_root(options,root);
    const auto bin=engine/"bin";
    if (options.use_profile) select_profile(options,root,engine);
    const auto frontend = root/"frontend";
    Args server{bin/("orbit_server"+std::string(suffix)),"--allow-disable"};
    for (const auto& id:options.applications) {
        const auto dir=backend_dir(root,engine,id);
        require(std::filesystem::is_regular_file(dir/"mod.json"),"Missing selected application");
        server.emplace_back("--application");
        server.push_back(dir);
        if (std::find(options.frontends.begin(),options.frontends.end(),id)==options.frontends.end())
            add_package(options.frontends,id);
    }
    if (options.contacts && !options.connect) {
        const auto jolt = bin/("JoltConsumer"+std::string(suffix));
        require(std::filesystem::is_regular_file(jolt),"Missing JoltConsumer, use --no-contacts for a free world");
        server.emplace_back("--jolt");
        server.push_back(jolt);
    }
    for (const auto& id : options.backends) {
        const auto dir=backend_dir(root,engine,id);
        require(std::filesystem::is_regular_file(dir/"mod.json"),"Missing selected backend package");
        server.emplace_back("--mod");
        server.push_back(dir);
    }
    for (const auto& id : options.frontends)
        require(std::filesystem::is_directory(frontend/"mods"/id/"frontend"),"Missing selected frontend package");
    const auto godot = options.godot.empty() ? root/"bin"/("godot"+std::string(suffix)) : options.godot;
    require(options.connect || std::filesystem::is_regular_file(server.front()), "Missing orbit_server in engine bin directory");
    require(std::filesystem::is_regular_file(frontend/"project.godot"),"Missing frontend/project.godot");
    require(std::filesystem::is_regular_file(godot), "Missing Godot executable, use --godot PATH");
    Args client{godot};
    if (options.headless) client.emplace_back("--headless");
    else {
        client.emplace_back("--rendering-method");
        client.emplace_back("gl_compatibility");
    }
    client.emplace_back("--path");
    client.push_back(frontend);
    client.emplace_back("--");
    if (options.self_test) client.emplace_back("--self-test");
    if (!options.screenshot.empty())
        client.emplace_back(Path("--screenshot=").native()+options.screenshot.native());

    Owner owner;
    std::unique_ptr<Child> backend;
    if (!options.connect) backend=std::make_unique<Child>(owner,server);
    const auto connection = readiness(backend.get(),options.frontends);
    if (stopping()) return 0;
#ifndef _WIN32
    if (options.connect) ::fcntl(STDIN_FILENO,F_SETFD,FD_CLOEXEC);
#endif
    Child viewer(owner,client,&connection);
    const auto deadline = Clock::now()+90s;
    while (!stopping()) {
        const int code = viewer.status();
        if (code >= 0) return code;
        require(!backend || backend->status() < 0, "Sandbox stopped while the client was running");
        if (options.self_test) require(Clock::now() < deadline,"Godot self-test timed out");
        std::this_thread::sleep_for(25ms);
    }
    return 0;
}
} // namespace

#ifdef _WIN32
int wmain(int argc, wchar_t** argv) {
#else
int main(int argc, char** argv) {
#endif
    try {
        return run(parse(argc,argv));
    } catch (const std::exception& error) {
        if (stopping()) return 0;
        std::cerr << "orbit: " << error.what() << '\n';
        return 1;
    }
}
