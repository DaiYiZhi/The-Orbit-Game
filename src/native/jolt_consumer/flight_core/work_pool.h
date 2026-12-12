#pragma once
#include <condition_variable>
#include <functional>
#include <thread>

namespace {
// A process owns one bounded pool; no per-craft threads or writable shared
// simulations. The caller is lane zero. Concurrent callers serialize here.
class GroupPool {
    std::mutex invocation_, mutex_;
    std::condition_variable work_, done_;
    std::vector<std::thread> threads_;
    std::function<void(size_t)> task_;
    size_t generation_=0, lanes_=1, count_=0, pending_=0;
    bool stopping_=false;
public:
    GroupPool() {
        try {
            for (size_t lane=1;lane<4;++lane) threads_.emplace_back([this,lane] {
                size_t seen=0;
                std::unique_lock<std::mutex> lock(mutex_);
                while (true) {
                    work_.wait(lock,[&]{return stopping_ || generation_!=seen;});
                    if (stopping_) return;
                    seen=generation_;
                    if (lane>=lanes_) continue;
                    const size_t stride=lanes_, count=count_;
                    lock.unlock();
                    for (size_t i=lane;i<count;i+=stride) task_(i);
                    lock.lock();
                    if (!--pending_) done_.notify_one();
                }
            });
        } catch (...) { stop(); throw; }
    }
    void stop() {
        { std::lock_guard<std::mutex> lock(mutex_); stopping_=true; }
        work_.notify_all();
        for (auto& thread:threads_) if (thread.joinable()) thread.join();
    }
    ~GroupPool() { stop(); }
    void run(size_t count,size_t lanes,std::function<void(size_t)> task) {
        std::lock_guard<std::mutex> invocation(invocation_);
        {
            std::lock_guard<std::mutex> lock(mutex_);
            task_=std::move(task); count_=count; lanes_=lanes; pending_=lanes-1; ++generation_;
        }
        work_.notify_all();
        for (size_t i=0;i<count;i+=lanes) task_(i);
        std::unique_lock<std::mutex> lock(mutex_);
        done_.wait(lock,[&]{return pending_==0;});
        task_=nullptr;
    }
};

GroupPool& shared_pool() {
    static GroupPool pool;
    return pool;
}
}
