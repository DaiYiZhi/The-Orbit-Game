#pragma once

#include <windows.h>
#include <bcrypt.h>

#include <algorithm>
#include <array>
#include <cstddef>
#include <limits>
#include <stdexcept>
#include <string>

namespace orbit::platform {
class Sha256 {
    BCRYPT_ALG_HANDLE algorithm_{};
    BCRYPT_HASH_HANDLE hash_{};
public:
    Sha256() {
        if (BCryptOpenAlgorithmProvider(&algorithm_,BCRYPT_SHA256_ALGORITHM,nullptr,0)<0)
            throw std::runtime_error("BCrypt SHA256 unavailable");
        if (BCryptCreateHash(algorithm_,&hash_,nullptr,0,nullptr,0,0)<0) {
            BCryptCloseAlgorithmProvider(algorithm_,0);
            throw std::runtime_error("Cannot initialize SHA256");
        }
    }
    Sha256(const Sha256&)=delete;
    Sha256& operator=(const Sha256&)=delete;
    ~Sha256() {
        BCryptDestroyHash(hash_);
        BCryptCloseAlgorithmProvider(algorithm_,0);
    }
    void update(const void* bytes,std::size_t n) {
        auto p=static_cast<const unsigned char*>(bytes);
        while (n) {
            const auto part=static_cast<ULONG>(std::min<std::size_t>(n,std::numeric_limits<ULONG>::max()));
            if (BCryptHashData(hash_,const_cast<unsigned char*>(p),part,0)<0)
                throw std::runtime_error("Cannot update SHA256");
            n-=part;
            p+=part;
        }
    }
    std::string finish() {
        std::array<unsigned char,32> digest{};
        if (BCryptFinishHash(hash_,digest.data(),digest.size(),0)<0)
            throw std::runtime_error("Cannot finalize SHA256");
        constexpr char digits[]="0123456789abcdef";
        std::string result;
        for (auto b:digest) { result+=digits[b>>4]; result+=digits[b&15]; }
        return result;
    }
};
} // namespace orbit::platform
