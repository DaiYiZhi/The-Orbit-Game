#include "gravity.hpp"

#include <algorithm>
#include <cmath>
#include <condition_variable>
#include <mutex>
#include <stdexcept>
#include <thread>
#if defined(__GNUC__) && defined(__x86_64__)
#include <immintrin.h>
#define ORBIT_AVX2
#endif

namespace orbit {
namespace {
using detail::Gravity;
using detail::GravityRow;
using Job = void (*)(const GravityRow*,GravityRow*,size_t,size_t,size_t,double,double);

bool vectorized() {
#ifdef ORBIT_AVX2
    return __builtin_cpu_supports("avx2");
#else
    return false;
#endif
}

// Each target sums all sources in their original order. This also matches
// REBOUND BASIC's serial pair order at each target. Avoid reassociation,
// approximate reciprocals, denormal flushing and cross-thread reductions.
void scalar(const GravityRow* rows,GravityRow* out,size_t count,size_t first,size_t last,
            double G,double eps2) noexcept {
    for (size_t i=first;i<last;++i) {
        double x=0,y=0,z=0;
        for (size_t j=0;j<count;++j) {
            if (i==j || rows[j][3]==0) continue;
            const double dx=rows[j][0]-rows[i][0];
            const double dy=rows[j][1]-rows[i][1];
            const double dz=rows[j][2]-rows[i][2];
            const double r=std::sqrt(dx*dx+dy*dy+dz*dz+eps2);
            const double k=G/(r*r*r)*rows[j][3];
            x+=k*dx;
            y+=k*dy;
            z+=k*dz;
        }
        out[i]={x,y,z,0};
    }
}

#ifdef ORBIT_AVX2
__attribute__((target("avx2")))
void avx2(const GravityRow* rows,GravityRow* out,size_t count,size_t first,size_t last,
          double G,double eps2) noexcept {
    const auto gravity=_mm256_set1_pd(G);
    const auto epsilon=_mm256_set1_pd(eps2);
    size_t i=first;
    for (;i+4<=last;i+=4) {
        const auto x=_mm256_set_pd(rows[i+3][0],rows[i+2][0],rows[i+1][0],rows[i][0]);
        const auto y=_mm256_set_pd(rows[i+3][1],rows[i+2][1],rows[i+1][1],rows[i][1]);
        const auto z=_mm256_set_pd(rows[i+3][2],rows[i+2][2],rows[i+1][2],rows[i][2]);
        const auto indices=_mm256_set_pd(i+3,i+2,i+1,i);
        auto ax=_mm256_setzero_pd(),ay=ax,az=ax;
        for (size_t j=0;j<count;++j) {
            const auto& s=rows[j];
            if (s[3]==0) continue;
            const auto dx=_mm256_sub_pd(_mm256_set1_pd(s[0]),x);
            const auto dy=_mm256_sub_pd(_mm256_set1_pd(s[1]),y);
            const auto dz=_mm256_sub_pd(_mm256_set1_pd(s[2]),z);
            const auto xy=_mm256_add_pd(_mm256_mul_pd(dx,dx),_mm256_mul_pd(dy,dy));
            auto r2=_mm256_add_pd(_mm256_add_pd(xy,_mm256_mul_pd(dz,dz)),epsilon);
            // Only the lane with this source ID is masked. Distinct positive
            // sources at a true singularity are rejected, never conflated.
            if (j-i<4) {
                const auto self=_mm256_cmp_pd(indices,_mm256_set1_pd(j),_CMP_EQ_OQ);
                r2=_mm256_blendv_pd(r2,_mm256_set1_pd(1.),self);
            }
            const auto r=_mm256_sqrt_pd(r2);
            const auto cube=_mm256_mul_pd(_mm256_mul_pd(r,r),r);
            const auto factor=_mm256_mul_pd(_mm256_div_pd(gravity,cube),_mm256_set1_pd(s[3]));
            ax=_mm256_add_pd(ax,_mm256_mul_pd(dx,factor));
            ay=_mm256_add_pd(ay,_mm256_mul_pd(dy,factor));
            az=_mm256_add_pd(az,_mm256_mul_pd(dz,factor));
        }
        alignas(32) double a[4],b[4],c[4];
        _mm256_store_pd(a,ax);
        _mm256_store_pd(b,ay);
        _mm256_store_pd(c,az);
        for (size_t j=0;j<4;++j) out[i+j]={a[j],b[j],c[j],0};
    }
    scalar(rows,out,count,i,last,G,eps2);
}
#endif

// Each instance owns its threads and work buffers. A generation barrier
// publishes one immutable stage, then waits for disjoint target blocks.
// No locking during the N² work and no background spin between stages.
class Direct final : public Gravity {
    std::vector<std::thread> workers_;
    std::mutex mutex_;
    std::condition_variable work_,done_;
    unsigned pending_=0;
    std::uint64_t sequence_=0;
    bool quit_=false;
    double g_=0,eps2_=0;
    unsigned threads_;
    Job job_=scalar;

    void compute(unsigned rank) noexcept {
        const size_t n=rows.size();
        const size_t groups=(n+3)/4;
        const size_t first=4*(rank*groups/threads_);
        const size_t last=std::min(n,4*((rank+1)*groups/threads_));
        job_(rows.data(),accelerations.data(),n,first,last,g_,eps2_);
    }
    void worker(unsigned rank) {
        std::uint64_t seen=0;
        std::unique_lock<std::mutex> lock(mutex_);
        while (true) {
            work_.wait(lock,[&]{return quit_ || seen!=sequence_;});
            if (quit_) return;
            seen=sequence_;
            lock.unlock();
            compute(rank);
            lock.lock();
            if (--pending_==0) done_.notify_one();
        }
    }
    void stop() {
        {
            std::lock_guard<std::mutex> lock(mutex_);
            quit_=true;
        }
        work_.notify_all();
        for (auto& t:workers_) t.join();
    }
public:
    Direct(size_t n,unsigned threads):Gravity(n),threads_(threads) {
#ifdef ORBIT_AVX2
        if (vectorized()) job_=avx2;
#endif
        workers_.reserve(threads_-1);
        try {
            for (unsigned rank=1;rank<threads_;++rank)
                workers_.emplace_back([this,rank]{worker(rank);});
        } catch (...) {
            stop();
            throw;
        }
    }
    ~Direct() override { stop(); }
    bool evaluate(double G,double eps2) noexcept override {
        g_=G;
        eps2_=eps2;
        if (threads_==1) {
            compute(0);
            return true;
        }
        {
            std::lock_guard<std::mutex> lock(mutex_);
            pending_=threads_-1;
            ++sequence_;
        }
        work_.notify_all();
        compute(0);
        std::unique_lock<std::mutex> lock(mutex_);
        done_.wait(lock,[this]{return !pending_;});
        return true;
    }
};

void validate(const WorldSpec& spec) {
    const auto selected=spec.gravity_backend;
    if (selected!=GravityBackend::Reference && selected!=GravityBackend::Direct &&
        selected!=GravityBackend::OpenCL && selected!=GravityBackend::CUDA)
        throw std::invalid_argument("Unknown gravitational acceleration backend");
    if (selected!=GravityBackend::Reference && spec.mode!=Mode::NBody)
        throw std::invalid_argument("Accelerated gravity requires an N-body world");
    if (!spec.gravity_threads || spec.gravity_threads>64 ||
        (spec.mode!=Mode::Rail && selected!=GravityBackend::Direct && spec.gravity_threads!=1))
        throw std::invalid_argument("Choose 1 to 64 threads for Rail or direct gravity, 1 for other backends");
#ifndef ORBIT_BUILD_GPU
    if (selected==GravityBackend::OpenCL || selected==GravityBackend::CUDA)
        throw std::runtime_error("GPU gravity was disabled in this build");
#endif
}
} // namespace

GravityInfo gravity_info(const WorldSpec& spec,std::size_t bodies) {
    validate(spec);
    if (spec.mode==Mode::Rail) {
        const auto lanes=std::clamp<std::size_t>(bodies/64,1,spec.gravity_threads);
        return {"rail","CPU",static_cast<unsigned>(lanes)};
    }
    if (spec.gravity_backend==GravityBackend::Reference) return {"rebound-basic","CPU",1};
#ifdef ORBIT_BUILD_GPU
    if (spec.gravity_backend==GravityBackend::OpenCL) return {"opencl-fp64",detail::opencl_device(),1};
    if (spec.gravity_backend==GravityBackend::CUDA) return {"cuda-fp64",detail::cuda_device(),1};
#endif
    const auto groups=bodies/4+(bodies%4!=0);
    const auto threads=std::max<size_t>(1,std::min<size_t>(groups,spec.gravity_threads));
    return {vectorized() && bodies>=4 ? "direct-avx2" : "direct-scalar","CPU",static_cast<unsigned>(threads)};
}

std::unique_ptr<detail::Gravity> detail::create_gravity(const WorldSpec& spec,std::size_t bodies) {
    validate(spec);
    if (spec.gravity_backend==GravityBackend::Reference) return {};
#ifdef ORBIT_BUILD_GPU
    if (spec.gravity_backend==GravityBackend::OpenCL) return create_opencl(bodies);
    if (spec.gravity_backend==GravityBackend::CUDA) return create_cuda(bodies);
#endif
    return std::make_unique<Direct>(bodies,gravity_info(spec,bodies).threads);
}
} // namespace orbit
