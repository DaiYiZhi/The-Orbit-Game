#pragma once
#include <cstddef>
#include <limits>
#include <utility>
#include <vector>

namespace {
// One entry per live plan, ordered by physical time and then stable body ID.
// A revision competes with the next key of its current plan in the same slot.
class EventQueue {
    using Key = std::pair<double,int>;
    std::vector<Key> heap;
    std::vector<size_t> positions;
    static constexpr size_t absent=std::numeric_limits<size_t>::max();

    // One preallocated heap entry per slot. Repair the reverse index on
    // every move, so cancellation never leaves a tombstone in the queue.
    void place(size_t i,Key key) {
        while (i && key<heap[(i-1)/2]) {
            heap[i]=heap[(i-1)/2];
            positions[heap[i].second]=i;
            i=(i-1)/2;
        }
        while (2*i+1<heap.size()) {
            size_t child=2*i+1;
            if (child+1<heap.size() && heap[child+1]<heap[child]) ++child;
            if (!(heap[child]<key)) break;
            heap[i]=heap[child];
            positions[heap[i].second]=i;
            i=child;
        }
        heap[i]=key;
        positions[key.second]=i;
    }
public:
    static constexpr double never=std::numeric_limits<double>::infinity();
    explicit EventQueue(size_t count):positions(count,absent) { heap.reserve(count); }
    double next() const noexcept { return heap.empty() ? never : heap.front().first; }
    void set(int slot,double t) {
        size_t i=positions[slot];
        if (t==never) {
            if (i==absent) return;
            const auto last=heap.back();
            heap.pop_back();
            positions[slot]=absent;
            if (i<heap.size()) place(i,last);
        } else {
            if (i==absent) { i=heap.size(); heap.emplace_back(); }
            place(i,{t,slot});
        }
    }
    int pop() {
        const int slot=heap.front().second;
        set(slot,never);
        return slot;
    }
};
}
