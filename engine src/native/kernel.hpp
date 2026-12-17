#pragma once

#include "orbit/engine.hpp"
#include <cstddef>

class Rail;

namespace orbit::detail {
class RotationWindow;
struct VerifiedRail;

// Private to the numeric adapter. Only the read-only mapped data are shared
// with the file reader. Interpolation caches belong to the individual kernel.
struct RailData {
    std::shared_ptr<const VerifiedRail> backing;
    std::shared_ptr<::Rail> source;
    std::vector<BodySpec> bodies;
    std::string digest;
    double start{}, end{}, dt{};
    double metres=1.;
    bool sample_si(double t) const noexcept;
};
RailData load_rail(const WorldSpec&);

// REBOUND owns the allocation convention. Keep its immutable buffer directly
// through rollback or checkpoint publication instead of cloning it per window.
struct SolverImage {
    std::shared_ptr<const char> bytes;
    std::size_t length{};
    bool empty() const noexcept { return !length; }
    std::size_t size() const noexcept { return length; }
    const char* data() const noexcept { return bytes.get(); }
};

class Kernel final {
public:
    Kernel(const WorldSpec&, const std::vector<BodySpec>& dynamic, double time_s,
           const SolverImage& saved = {});
    ~Kernel();
    Kernel(Kernel&&) noexcept;
    Kernel& operator=(Kernel&&) noexcept;
    double time_s() const;
    const std::vector<BodySpec>& rail_bodies() const;
    double rail_end() const;
    double rail_dt() const;
    double rail_start() const;
    std::string rail_digest() const;
    // One row per active input: target, reference (-2-j for Rail j), frame,
    // mode, epoch, duration, vector[3], rate[3], mass[3], reserved zero.
    void configure(const std::vector<std::array<double,16>>& rows, bool reset);
    void kick(std::size_t dynamic_index, Vec3 dv);
    // Before commit, sample() exposes the pending window for contact review.
    // Rollback restores both the saved solver and the previous accepted window.
    std::vector<double> advance(double target, const RotationWindow* rotation = nullptr,bool retain=true);
    bool rail_clearance(const std::vector<BodySpec>& bodies,const std::vector<bool>& included) const;
    void commit() noexcept;
    void rollback(const SolverImage& saved, const std::vector<std::array<double,16>>& rows);
    std::vector<Row> state() const;
    std::vector<Row> sample(const std::vector<double>& times) const;
    SolverImage save() const;

private:
    struct Impl;
    std::unique_ptr<Impl> impl_;
};
} // namespace orbit::detail
