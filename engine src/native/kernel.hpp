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

// In-process IAS15 state. Published checkpoints own immutable images. The
// per-window rollback buffer never escapes its kernel.
struct SolverImage;

class Kernel final {
public:
    Kernel(const WorldSpec&, const std::vector<BodySpec>& dynamic, double time_s,
           const SolverImage* saved = nullptr);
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
    void prepare_rollback();
    void rollback(const std::vector<std::array<double,16>>& rows);
    std::vector<Row> state() const;
    std::vector<Row> sample(const std::vector<double>& times,
                            const std::vector<std::size_t>* slots=nullptr) const;
    std::vector<std::vector<Row>> sample_epochs(const std::vector<double>& times) const;
    std::vector<Row> sample_ranges(const std::vector<SampleRange>& requests,std::size_t count) const;
    std::shared_ptr<const SolverImage> save() const;

private:
    struct Impl;
    std::unique_ptr<Impl> impl_;
};
} // namespace orbit::detail
