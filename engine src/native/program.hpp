#pragma once

#include "contact.hpp"
#include "rotation.hpp"
#include <limits>
#include <map>
#include <unordered_map>

namespace orbit::detail {

double start(const Input& input);
double end(const Input& input);
const std::string& target(const Input& input);
const Channel& channel(const Input& input);
using Slots = std::unordered_map<std::string, std::size_t>;

struct Interval {
    bool body_forces = false;
    double stop = std::numeric_limits<double>::infinity();
    std::vector<std::array<double,16>> rows;
    std::vector<double> fixed;
    std::vector<MassCurve> variable;
    std::vector<AngularLoad> angular;
    std::vector<double> masses(const std::vector<double>& times) const;
    std::vector<double> masses(const std::vector<double>& times,const std::vector<std::size_t>& slots) const;
};

struct Schedule {
    std::vector<Input> commands;
    std::map<double,std::vector<std::size_t>> boundaries;
    std::vector<double> edges;
    Schedule(const std::vector<BodySpec>& bodies, std::size_t rails, const Slots& slots,
             const Geometry& geometry, std::vector<Input> inputs);
    Interval at(const std::vector<BodySpec>& bodies, std::size_t rails, const Slots& slots,
                double t) const;
    std::vector<Input> trim(const std::string& id, double t, const Channel& key = {}) const;
private:
    std::map<std::size_t,std::vector<std::size_t>> histories_;
    std::map<std::size_t,std::vector<double>> rotation_edges_;
};

} // namespace orbit::detail
