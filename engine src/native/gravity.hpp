#pragma once

#include <orbit/engine.hpp>

namespace orbit::detail {

// A kernel has a fixed roster. Only Cartesian positions change during
// an IAS15 trial stage. Fields are contiguous for both CPU and GPU work.
using GravityRow=std::array<double,4>;
static_assert(sizeof(GravityRow)==32);
struct Gravity {
    std::vector<GravityRow> rows;
    std::vector<GravityRow> accelerations;
    explicit Gravity(std::size_t count):rows(count),accelerations(count) {}
    virtual ~Gravity()=default;
    virtual bool evaluate(double G, double eps2) noexcept=0;
};
std::unique_ptr<Gravity> create_gravity(const WorldSpec& spec,std::size_t bodies);
std::string opencl_device();
std::unique_ptr<Gravity> create_opencl(std::size_t bodies);
std::string cuda_device();
std::unique_ptr<Gravity> create_cuda(std::size_t bodies);
} // namespace orbit::detail
