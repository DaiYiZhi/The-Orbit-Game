#include "websocket.hpp"

#include <algorithm>
#include <array>
#include <cerrno>
#include <csignal>
#include <cstdint>
#include <map>
#include <stdexcept>
#include <system_error>

#ifdef _WIN32
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h>
#include <bcrypt.h>
#else
#include <arpa/inet.h>
#include <netinet/tcp.h>
#include <openssl/evp.h>
#include <openssl/rand.h>
#include <poll.h>
#include <sys/socket.h>
#include <unistd.h>
#endif

namespace local {
namespace {
using namespace std::chrono_literals;

#ifdef _WIN32
constexpr int send_flags = 0;
volatile LONG stop = 0;
BOOL WINAPI interrupt(DWORD reason) {
    if (reason != CTRL_C_EVENT && reason != CTRL_BREAK_EVENT && reason != CTRL_CLOSE_EVENT)
        return FALSE;
    ::InterlockedExchange(&stop, 1);
    return TRUE;
}

struct Network {
    Network() {
        WSADATA data{};
        const auto error = ::WSAStartup(MAKEWORD(2, 2), &data);
        if (error) throw std::system_error(error, std::system_category(), "WSAStartup");
        if (!::SetConsoleCtrlHandler(interrupt, TRUE)) {
            const auto code = ::GetLastError();
            ::WSACleanup();
            throw std::system_error(code, std::system_category(), "Console control handler");
        }
    }
    ~Network() {
        ::SetConsoleCtrlHandler(interrupt, FALSE);
        ::WSACleanup();
    }
};

void close_fd(SocketHandle fd) { ::closesocket(fd); }

[[noreturn]] void socket_error(const char* what) {
    throw std::system_error(::WSAGetLastError(), std::system_category(), what);
}

bool retry() {
    const auto e = ::WSAGetLastError();
    return e == WSAEINTR || e == WSAEWOULDBLOCK;
}

void nonblocking(SocketHandle fd) {
    u_long on = 1;
    if (::ioctlsocket(fd, FIONBIO, &on) != 0) socket_error("Nonblocking socket");
    if (!::SetHandleInformation(reinterpret_cast<HANDLE>(fd), HANDLE_FLAG_INHERIT, 0))
        throw std::system_error(::GetLastError(), std::system_category(), "Non-inheritable socket");
}
#else
constexpr int send_flags = MSG_NOSIGNAL;
volatile std::sig_atomic_t stop = 0;
void interrupt(int) { stop = 1; }
void close_fd(SocketHandle fd) { ::close(fd); }
bool retry() { return errno == EINTR || errno == EAGAIN; }

[[noreturn]] void socket_error(const char* what) {
    throw std::system_error(errno, std::generic_category(), what);
}
#endif

bool wait_for(SocketHandle fd, short interest, Clock::time_point deadline) {
    pollfd p{fd, interest, 0};
    while (!stopping()) {
        const auto left = std::chrono::ceil<std::chrono::milliseconds>(deadline-Clock::now());
        if (left <= 0ms) return false;
        const auto delay = static_cast<int>(std::min(left, 100ms).count());
#ifdef _WIN32
        const int result = ::WSAPoll(&p, 1, delay);
#else
        const int result = ::poll(&p, 1, delay);
#endif
        if (result > 0) {
            if (p.revents & interest) return true;
            throw std::runtime_error("Socket closed");
        }
        if (result < 0 && !retry()) socket_error("Socket poll");
    }
    throw std::runtime_error("Shutdown");
}

#ifdef _WIN32
void sha1(std::string_view input, std::array<unsigned char,20>& out) {
    BCRYPT_ALG_HANDLE algorithm = nullptr;
    BCRYPT_HASH_HANDLE hash = nullptr;
    if (::BCryptOpenAlgorithmProvider(&algorithm, BCRYPT_SHA1_ALGORITHM, nullptr, 0) < 0)
        throw std::runtime_error("SHA-1 unavailable");
    const bool ok = ::BCryptCreateHash(algorithm, &hash, nullptr, 0, nullptr, 0, 0) >= 0 &&
                    ::BCryptHashData(hash, reinterpret_cast<PUCHAR>(const_cast<char*>(input.data())),
                                     static_cast<ULONG>(input.size()), 0) >= 0 &&
                    ::BCryptFinishHash(hash, out.data(), static_cast<ULONG>(out.size()), 0) >= 0;
    if (hash) ::BCryptDestroyHash(hash);
    ::BCryptCloseAlgorithmProvider(algorithm, 0);
    if (!ok) throw std::runtime_error("WebSocket digest unavailable");
}
#endif

std::string websocket_accept(const std::string& key) {
    constexpr std::string_view alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    // For a 16-byte nonce the last sextet contains just two significant bits.
    if (key.size() != 24 || key.find_first_not_of(alphabet) != 22 || key.substr(22) != "==" ||
        alphabet.find(key[21]) % 16 != 0)
        throw std::runtime_error("Invalid WebSocket nonce");
    const auto input = key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";
    std::array<unsigned char, 20> sha{};
#ifdef _WIN32
    sha1(input, sha);
#else
    unsigned n = 0;
    if (EVP_Digest(input.data(), input.size(), sha.data(), &n, EVP_sha1(), nullptr) != 1 || n != 20)
        throw std::runtime_error("WebSocket digest unavailable");
#endif
    // RFC 6455 uses the padded base64 encoding of exactly 20 SHA-1 bytes.
    std::string result;
    for (std::size_t i=0; i<sha.size(); i+=3) {
        const unsigned last = i+2 < sha.size() ? sha[i+2] : 0;
        const unsigned word = (sha[i] << 16) | (sha[i+1] << 8) | last;
        result += alphabet[word >> 18];
        result += alphabet[(word >> 12) & 63];
        result += alphabet[(word >> 6) & 63];
        result += i+2 < sha.size() ? alphabet[word & 63] : '=';
    }
    return result;
}

std::string trim(std::string_view s) {
    const auto first = s.find_first_not_of(" \t");
    return first == s.npos ? "" : std::string(s.substr(first, s.find_last_not_of(" \t")-first+1));
}

std::string lower(std::string s) {
    for (char& c : s) if (c >= 'A' && c <= 'Z') c = static_cast<char>(c-'A'+'a');
    return s;
}

bool has_upgrade(std::string_view values) {
    for (;;) {
        const auto comma = values.find(',');
        if (lower(trim(values.substr(0, comma))) == "upgrade") return true;
        if (comma == values.npos) return false;
        values.remove_prefix(comma+1);
    }
}
} // namespace

std::string token() {
    std::array<unsigned char, 32> bytes{};
#ifdef _WIN32
    if (::BCryptGenRandom(nullptr, bytes.data(), static_cast<ULONG>(bytes.size()), BCRYPT_USE_SYSTEM_PREFERRED_RNG) < 0)
        throw std::runtime_error("Session random source failed");
#else
    if (RAND_bytes(bytes.data(), bytes.size()) != 1) throw std::runtime_error("Session random source failed");
#endif
    constexpr char hex[] = "0123456789abcdef";
    std::string result;
    for (const auto value : bytes) {
        result += hex[value >> 4];
        result += hex[value & 15];
    }
    return result;
}

bool stopping() {
#ifdef _WIN32
    return ::InterlockedCompareExchange(&stop, 0, 0) != 0;
#else
    return stop != 0;
#endif
}

Listener::Listener() {
#ifdef _WIN32
    static Network network;
    static_assert(sizeof(SOCKET) == sizeof(SocketHandle));
    fd_ = ::WSASocketW(AF_INET, SOCK_STREAM, IPPROTO_TCP, nullptr, 0, WSA_FLAG_OVERLAPPED);
#else
    std::signal(SIGTERM, interrupt);
    std::signal(SIGINT, interrupt);
    fd_ = ::socket(AF_INET, SOCK_STREAM | SOCK_CLOEXEC | SOCK_NONBLOCK, 0);
#endif
    if (fd_ == invalid_socket) socket_error("Listener");
    try {
#ifdef _WIN32
        nonblocking(fd_);
        const int exclusive = 1;
        if (::setsockopt(fd_, SOL_SOCKET, SO_EXCLUSIVEADDRUSE, reinterpret_cast<const char*>(&exclusive),
                         sizeof(exclusive)) != 0) socket_error("Exclusive loopback listener");
#endif
        sockaddr_in addr{};
        addr.sin_family = AF_INET;
        addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        socklen_t size = sizeof(addr);
        if (::bind(fd_, reinterpret_cast<sockaddr*>(&addr), size) != 0 ||
            ::getsockname(fd_, reinterpret_cast<sockaddr*>(&addr), &size) != 0 || ::listen(fd_, 4) != 0)
            socket_error("Loopback bind");
        port_ = ntohs(addr.sin_port);
    } catch (...) {
        close_fd(fd_);
        throw;
    }
}

Listener::~Listener() { close_fd(fd_); }

SocketHandle Listener::accept() const {
    while (!stopping()) {
        if (!wait_for(fd_, POLLIN, Clock::now()+1s)) continue;
#ifdef _WIN32
        const auto fd = ::accept(fd_, nullptr, nullptr);
        if (fd == invalid_socket) {
            if (retry() || ::WSAGetLastError() == WSAECONNRESET) continue;
            socket_error("Accept");
        }
        try { nonblocking(fd); }
        catch (...) { close_fd(fd); throw; }
#else
        const int fd = ::accept4(fd_, nullptr, nullptr, SOCK_CLOEXEC | SOCK_NONBLOCK);
        if (fd == invalid_socket) {
            if (retry() || errno == ECONNABORTED) continue;
            socket_error("Accept");
        }
#endif
        const int on = 1;
        ::setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, reinterpret_cast<const char*>(&on), sizeof(on));
        return fd;
    }
    return invalid_socket;
}

Socket::~Socket() { close_fd(fd_); }

bool Socket::readable(Clock::time_point deadline) const {
    return wait_for(fd_, POLLIN, deadline);
}

void Socket::read(void* output, std::size_t bytes, Clock::time_point deadline) {
    auto* p = static_cast<char*>(output);
    while (bytes != 0) {
        if (!readable(deadline)) throw std::runtime_error("Read deadline expired");
        const auto n = ::recv(fd_, p, static_cast<int>(bytes), 0);
        if (n < 0 && retry()) continue;
        if (n <= 0) throw std::runtime_error("Disconnected");
        p += n;
        bytes -= n;
    }
}

void Socket::write(std::string_view data, Clock::time_point deadline) {
    while (!data.empty()) {
        if (!wait_for(fd_, POLLOUT, deadline)) throw std::runtime_error("Write deadline expired");
        const auto n = ::send(fd_, data.data(), static_cast<int>(data.size()), send_flags);
        if (n < 0 && retry()) continue;
        if (n <= 0) throw std::runtime_error("Disconnected");
        data.remove_prefix(static_cast<std::size_t>(n));
    }
}

void Socket::upgrade() {
    // Do not read past the header. The first client frame may already be queued.
    const auto deadline = Clock::now()+5s;
    std::string data;
    while (data.size() < 4 || data.compare(data.size()-4, 4, "\r\n\r\n") != 0) {
        if (data.size() == 8192) throw std::runtime_error("Oversize request header");
        char c;
        read(&c, 1, deadline);
        data += c;
    }
    auto end = data.find("\r\n");
    if (data.substr(0,end) != "GET /flight HTTP/1.1") throw std::runtime_error("Incorrect endpoint");
    std::map<std::string,std::string> headers;
    while (end+4 < data.size()) {
        const auto begin = end+2;
        end = data.find("\r\n",begin);
        const auto colon = data.find(':',begin);
        if (colon == begin || colon >= end ||
            !headers.emplace(lower(data.substr(begin,colon-begin)), trim(data.substr(colon+1,end-colon-1))).second)
            throw std::runtime_error("Invalid header");
    }
    if (headers["host"].empty() || lower(headers["upgrade"]) != "websocket" ||
        !has_upgrade(headers["connection"]) || headers["sec-websocket-version"] != "13" ||
        headers.count("transfer-encoding") || (headers.count("content-length") && headers["content-length"] != "0"))
        throw std::runtime_error("Invalid upgrade");
    const auto accept = websocket_accept(headers["sec-websocket-key"]);
    write("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
          "Sec-WebSocket-Accept: " + accept + "\r\n\r\n", deadline);
    upgraded_ = true;
}

void Socket::send(unsigned opcode, std::string_view data) {
    if (data.size() > max_response) throw std::length_error("Oversize response");
    std::string header(1, static_cast<char>(0x80 | opcode));
    if (data.size() < 126) header += static_cast<char>(data.size());
    else {
        const bool large = data.size() > 65535;
        header += static_cast<char>(large ? 127 : 126);
        for (int bits = large ? 56 : 8; bits >= 0; bits -= 8)
            header += static_cast<char>(std::uint64_t(data.size()) >> bits);
    }
    const auto deadline = Clock::now()+5s;
    write(header, deadline);
    write(data, deadline);
}

void Socket::close(unsigned code) noexcept {
    if (!upgraded_) return;
    upgraded_ = false;
    const char bytes[] = {static_cast<char>(code >> 8), static_cast<char>(code)};
    try { send(8, std::string_view(bytes, 2)); } catch (...) {}
}

[[noreturn]] void Socket::fail(unsigned code) {
    close(code);
    throw std::runtime_error("Rejected WebSocket request");
}

std::optional<std::string> Socket::receive(Clock::time_point deadline) {
    if (!readable(deadline)) return {};
    // Apply one deadline to the whole message, including control frames
    // interleaved with fragmented text. Client binary commands are unsupported.
    const auto finish = Clock::now()+5s;
    std::string message;
    bool fragmented = false;
    for (int fragments = 0; fragments < 128; ++fragments) {
        unsigned char h[2];
        read(h, sizeof(h), finish);
        const bool final = h[0] & 128;
        const auto opcode = h[0] & 15;
        const int tag = h[1] & 127;
        if ((h[0] & 112) || !(h[1] & 128) || (opcode >= 8 && (!final || tag >= 126))) fail(1002);
        std::uint64_t n = tag;
        if (tag >= 126) {
            n = 0;
            for (int count = tag == 126 ? 2 : 8; count; --count) {
                unsigned char byte;
                read(&byte, 1, finish);
                n = (n << 8) | byte;
            }
            if (n < 126 || (tag == 127 && (n < 65536 || (n >> 63)))) fail(1002);
        }
        if (n > max_request || (opcode < 8 && message.size()+n > max_request)) fail(1009);
        unsigned char mask[4];
        read(mask, 4, finish);
        std::string frame(n, '\0');
        read(frame.data(), frame.size(), finish);
        for (std::size_t i=0; i<frame.size(); ++i) frame[i] ^= mask[i%4];
        if (opcode == 8) fail(n == 1 ? 1002 : 1000);
        if (opcode == 9 || opcode == 10) {
            if (opcode == 9) send(10, frame);
            if (!fragmented) return {};
            continue;
        }
        if (opcode == 2) fail(1003);
        if (opcode != (fragmented ? 0 : 1)) fail(1002);
        message += frame;
        if (final) return message;
        fragmented = true;
    }
    fail(1009);
}
} // namespace local
