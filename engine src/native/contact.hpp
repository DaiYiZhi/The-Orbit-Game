#pragma once

#include <orbit/engine.hpp>
#include <cstddef>
#include <set>
#include <utility>

namespace orbit::detail {

class Rotation;
class RotationWindow;

// Shared by the state reader, attitude integration and contact sweeps.
Vec3 center_at(const BodySpec&, double mass, Tensor* inertia = nullptr);
bool has_offset(const BodySpec&);

// Canonical ID pairs survive compaction of the sampled particle array.
using Touching = std::set<std::pair<std::string, std::string>>;

class JoltContacts {
    struct Pipe;
    std::filesystem::path program_;
    std::unique_ptr<Pipe> pipe_;
    friend class Geometry;
public:
    explicit JoltContacts(const std::filesystem::path& executable,bool lazy=false);
    ~JoltContacts();
    JoltContacts(JoltContacts&&) noexcept;
    JoltContacts& operator=(JoltContacts&&) noexcept;
};

class Geometry {
    struct Data;
    std::shared_ptr<const Data> data_;
public:
    Geometry(const std::vector<BodySpec>& bodies, std::size_t rail_count,const ContactQuery* query=nullptr);
    const std::vector<bool>& included() const;
    const std::vector<std::size_t>& contact_slots() const;
    void validate_mass_range(std::size_t index, double low, double high) const;
    void validate_rotation(std::size_t index) const;
    void properties(State& s, const Rotation* rotation = nullptr) const;
    void add_edges(double start, double end, std::vector<double>& times,
                   const RotationWindow* rotation = nullptr) const;

    // Input rows and masses are time-major in contact_slots() order. Only a complete reply for the
    // entire grid replaces the caller's staged overlap set.
    std::vector<Event> sweep(JoltContacts& jolt, const std::vector<double>& times,
                             const std::vector<Row>& states, const std::vector<double>& masses,
                             Touching& touching, const RotationWindow* rotation = nullptr) const;
};

} // namespace orbit::detail
