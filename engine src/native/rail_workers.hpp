#pragma once

#include <condition_variable>
#include <cstdint>
#include <mutex>
#include <thread>
#include <vector>

namespace orbit::detail {

// A fixed group for one world. Rank zero is its owner. Dispatch once for all
// seven Gauss-Radau stages, never once per particle or acceleration callback.
class RailWorkers {
    using Task=void(*)(void*,unsigned) noexcept;
    std::vector<std::thread> workers_;
    std::mutex mutex_;
    std::condition_variable ready_,done_;
    std::uint64_t sequence_{};
    unsigned pending_{};
    bool closing_{};
    Task task_{};
    void* job_{};

    void worker(unsigned rank) {
        std::uint64_t seen=0;
        std::unique_lock<std::mutex> lock(mutex_);
        for (;;) {
            ready_.wait(lock,[&]{return closing_ || seen!=sequence_;});
            if (closing_) return;
            seen=sequence_;
            lock.unlock();
            task_(job_,rank);
            lock.lock();
            if (--pending_==0) done_.notify_one();
        }
    }
    void close() {
        {
            std::lock_guard<std::mutex> lock(mutex_);
            closing_=true;
        }
        ready_.notify_all();
        for (auto& thread:workers_) thread.join();
    }
public:
    explicit RailWorkers(unsigned count) {
        workers_.reserve(count-1);
        try {
            for (unsigned i=1;i<count;++i) workers_.emplace_back([this,i]{worker(i);});
        } catch (...) { close(); throw; }
    }
    ~RailWorkers() { close(); }
    unsigned size() const noexcept { return static_cast<unsigned>(workers_.size()+1); }

    template<class Function> void run(Function&& fn) {
        static_assert(noexcept(fn(0u)),"Parallel callbacks cannot unwind through the C integrator");
        {
            std::lock_guard<std::mutex> lock(mutex_);
            task_=[](void* ptr,unsigned rank) noexcept { (*static_cast<Function*>(ptr))(rank); };
            job_=&fn;
            pending_=static_cast<unsigned>(workers_.size());
            ++sequence_;
        }
        ready_.notify_all();
        fn(0);
        std::unique_lock<std::mutex> lock(mutex_);
        done_.wait(lock,[&]{return pending_==0;});
    }
};

} // namespace orbit::detail
