#pragma once

#include <windows.h>
#include <algorithm>
#include <atomic>
#include <cstddef>
#include <filesystem>
#include <stdexcept>
#include <string>
#include <system_error>
#include <utility>
#include <vector>

namespace orbit::detail::win_contact {

[[noreturn]] inline void error(const char* what, DWORD code = GetLastError()) {
    throw std::system_error(static_cast<int>(code), std::system_category(), what);
}

class Handle {
    HANDLE value_ = nullptr;
public:
    Handle() = default;
    Handle(const Handle&) = delete;
    Handle& operator=(const Handle&) = delete;
    ~Handle() { close(); }
    HANDLE get() const { return value_; }
    void close() noexcept {
        if (value_) CloseHandle(value_);
        value_ = nullptr;
    }
    void take(HANDLE handle, const char* what) {
        if (handle == INVALID_HANDLE_VALUE || !handle) error(what);
        close();
        value_ = handle;
    }
};

// Only the three handles used for the child's standard streams may cross
// process creation, even if other parts of the host use inheritable handles.
class Attributes {
    std::vector<std::max_align_t> storage_;
    LPPROC_THREAD_ATTRIBUTE_LIST list_;
public:
    Attributes() {
        SIZE_T bytes = 0;
        InitializeProcThreadAttributeList(nullptr, 1, 0, &bytes);
        if (!bytes) error("Cannot size process attributes");
        storage_.resize(1 + bytes/sizeof(std::max_align_t));
        list_ = reinterpret_cast<LPPROC_THREAD_ATTRIBUTE_LIST>(storage_.data());
        if (!InitializeProcThreadAttributeList(list_, 1, 0, &bytes))
            error("Cannot allocate process attributes");
    }
    Attributes(const Attributes&) = delete;
    Attributes& operator=(const Attributes&) = delete;
    ~Attributes() { DeleteProcThreadAttributeList(list_); }
    LPPROC_THREAD_ATTRIBUTE_LIST inherit(HANDLE (&handles)[3]) {
        if (!UpdateProcThreadAttribute(list_, 0, PROC_THREAD_ATTRIBUTE_HANDLE_LIST,
                                       handles, sizeof(handles), nullptr, nullptr))
            error("Cannot restrict child handle inheritance");
        return list_;
    }
};

inline std::wstring executable(const std::filesystem::path& path) {
    std::wstring value = path.native();
    if (value.empty()) {
        constexpr auto key = L"THE_ORBIT_GAME_JOLT_EXECUTABLE";
        const auto n = GetEnvironmentVariableW(key, nullptr, 0);
        if (n) {
            value.resize(n);
            const auto written = GetEnvironmentVariableW(key, value.data(), n);
            if (written >= n) throw std::runtime_error("Jolt path changed during launch");
            value.resize(written);
        }
    }
    if (value.empty() || value.find(L'\0') != std::wstring::npos || value.find(L'"') != std::wstring::npos)
        throw std::invalid_argument("Specify JoltConsumer or THE_ORBIT_GAME_JOLT_EXECUTABLE");
    return std::filesystem::absolute(value).wstring();
}

// The child's handles are ordinary synchronous stdio handles. The parent
// ends use overlapped I/O so a wedged consumer cannot block shutdown.
inline void make_channel(Handle& parent, Handle& child, bool input, SECURITY_ATTRIBUTES& inheritance) {
    static std::atomic<unsigned long long> serial{0};
    const auto pipe = L"\\\\.\\pipe\\orbit-jolt-"+std::to_wstring(GetCurrentProcessId())+
                      L"-"+std::to_wstring(serial.fetch_add(1));
    const DWORD mode = (input ? PIPE_ACCESS_OUTBOUND : PIPE_ACCESS_INBOUND) |
                       FILE_FLAG_OVERLAPPED | FILE_FLAG_FIRST_PIPE_INSTANCE;
    parent.take(CreateNamedPipeW(pipe.c_str(), mode, PIPE_TYPE_BYTE | PIPE_READMODE_BYTE |
                PIPE_WAIT | PIPE_REJECT_REMOTE_CLIENTS, 1, 65536, 65536, 5000, nullptr),
                "Cannot create local Jolt pipe");
    // CreateFile connects to the listening instance before ConnectNamedPipe
    // would be issued. The synchronous open completes the connection.
    child.take(CreateFileW(pipe.c_str(), input ? GENERIC_READ : GENERIC_WRITE, 0, &inheritance,
                           OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, nullptr), "Cannot connect Jolt pipe");
}

class Worker {
    Handle input_, output_, process_, completed_;
    DWORD transfer(bool write, void* data, DWORD size) {
        const HANDLE stream = write ? input_.get() : output_.get();
        OVERLAPPED op{};
        op.hEvent = completed_.get();
        if (!ResetEvent(op.hEvent)) error("Cannot arm Jolt I/O");
        DWORD n=0;
        const BOOL done = write ? WriteFile(stream,data,size,&n,&op) : ReadFile(stream,data,size,&n,&op);
        if (!done) {
            if (GetLastError()!=ERROR_IO_PENDING) error("Jolt pipe closed");
            const DWORD wait = WaitForSingleObject(op.hEvent, 5000);
            if (wait!=WAIT_OBJECT_0) {
                // Retain the OVERLAPPED and the caller's buffer until the OS
                // acknowledges cancellation or a racing operation completes.
                CancelIoEx(stream,&op);
                GetOverlappedResult(stream,&op,&n,TRUE);
                throw std::runtime_error("Jolt contact I/O timed out");
            }
        }
        if (!GetOverlappedResult(stream,&op,&n,FALSE)) error("Jolt contact I/O failed");
        if (!n) throw std::runtime_error("Jolt contact stream ended");
        return n;
    }
public:
    Worker(const Worker&) = delete;
    Worker& operator=(const Worker&) = delete;
    explicit Worker(const std::filesystem::path& path) {
        const auto program = executable(path);
        auto command = L"\""+program+L"\" --flight-frames";
        completed_.take(CreateEventW(nullptr,TRUE,FALSE,nullptr), "Cannot create Jolt I/O event");
        SECURITY_ATTRIBUTES inherit{sizeof(SECURITY_ATTRIBUTES),nullptr,TRUE};
        Handle in, out, err;
        make_channel(input_, in, true, inherit);
        make_channel(output_, out, false, inherit);
        err.take(CreateFileW(L"NUL",GENERIC_WRITE,FILE_SHARE_READ | FILE_SHARE_WRITE,
                             &inherit,OPEN_EXISTING,FILE_ATTRIBUTE_NORMAL,nullptr), "Cannot redirect Jolt stderr");
        Attributes attributes;
        HANDLE handles[]={in.get(),out.get(),err.get()};
        STARTUPINFOEXW startup{};
        startup.StartupInfo.cb=sizeof(startup);
        startup.StartupInfo.dwFlags=STARTF_USESTDHANDLES;
        startup.StartupInfo.hStdInput=in.get();
        startup.StartupInfo.hStdOutput=out.get();
        startup.StartupInfo.hStdError=err.get();
        startup.lpAttributeList=attributes.inherit(handles);
        PROCESS_INFORMATION child{};
        if (!CreateProcessW(program.c_str(),command.data(),nullptr,nullptr,TRUE,
                            CREATE_NO_WINDOW | EXTENDED_STARTUPINFO_PRESENT,nullptr,nullptr,
                            &startup.StartupInfo,&child))
            error("Cannot start Jolt contact worker");
        CloseHandle(child.hThread);
        process_.take(child.hProcess,"Missing Jolt process handle");
    }
    ~Worker() {
        input_.close();
        output_.close();
        if (WaitForSingleObject(process_.get(),2000)==WAIT_TIMEOUT) {
            // Only this invocation's process handle is ever terminated.
            TerminateProcess(process_.get(),1);
            WaitForSingleObject(process_.get(),2000);
        }
    }
    void send(const void* data, std::size_t bytes) {
        auto* cursor = static_cast<const unsigned char*>(data);
        while (bytes) {
            const auto n=transfer(true,const_cast<unsigned char*>(cursor),
                                  static_cast<DWORD>(std::min<std::size_t>(bytes,1u<<20)));
            cursor+=n;
            bytes-=n;
        }
    }
    std::size_t receive(void* data, std::size_t capacity) {
        return transfer(false,data,static_cast<DWORD>(capacity));
    }
};
} // namespace orbit::detail::win_contact
