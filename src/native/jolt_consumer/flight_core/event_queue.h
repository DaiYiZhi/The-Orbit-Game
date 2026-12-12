#pragma once
#include <limits>
#include <set>
#include <utility>
#include <vector>

namespace {
// One entry per live plan, ordered by physical time and then stable body ID.
// A revision competes with the next key of its current plan in the same slot.
class EventQueue {
    using Key = std::pair<double,int>;
    std::set<Key> heap;
    std::vector<double> epochs;
public:
    static constexpr double never=std::numeric_limits<double>::infinity();
    explicit EventQueue(size_t count):epochs(count,never) {}
    double next() const noexcept { return heap.empty() ? never : heap.begin()->first; }
    void set(int slot,double t) {
        if (epochs[slot]!=never) heap.erase({epochs[slot],slot});
        epochs[slot]=t;
        if (t!=never) heap.emplace(t,slot);
    }
    int pop() {
        const int slot=heap.begin()->second;
        epochs[slot]=never;
        heap.erase(heap.begin());
        return slot;
    }
};
}
