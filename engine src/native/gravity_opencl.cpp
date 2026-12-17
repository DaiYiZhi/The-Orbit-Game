#include "gravity.hpp"
#include <algorithm>
#include <cstring>
#include <stdexcept>
#include <utility>
#ifdef _WIN32
#include <windows.h>
#else
#include <dlfcn.h>
#endif

namespace orbit::detail {
namespace {
// Optional OpenCL 1.2 ABI subset, loaded only on an explicit GPU request.
// Pointers are opaque handles. All supported targets have a 64-bit ABI.
using Ptr=void*;
using Int=std::int32_t;
using UInt=std::uint32_t;
using Bits=std::uint64_t;
static_assert(sizeof(Ptr)==8);
constexpr Bits device_gpu=1u<<2,mem_read_only=1u<<2,mem_write_only=1u<<1;
constexpr UInt available=0x1027,compiler=0x1028,name=0x102b,driver=0x102d,
               double_fp=0x1032,build_log=0x1183;
constexpr Bits denorm=1,inf_nan=2,nearest=4;

struct Library {
#ifdef _WIN32
    HMODULE module=LoadLibraryExW(L"OpenCL.dll",nullptr,LOAD_LIBRARY_SEARCH_SYSTEM32);
    ~Library() { if (module) FreeLibrary(module); }
#else
    Ptr module=dlopen("libOpenCL.so.1",RTLD_LOCAL|RTLD_NOW);
    ~Library() { if (module) dlclose(module); }
#endif
    template<class Function>
    Function* resolve(const char* symbol) const {
        if (!module) throw std::runtime_error("OpenCL unavailable: install an OpenCL GPU driver and ICD loader");
#ifdef _WIN32
        const auto address=GetProcAddress(module,symbol);
#else
        const auto address=dlsym(module,symbol);
#endif
        if (!address) throw std::runtime_error(std::string("OpenCL unavailable: missing ")+symbol);
        Function* fn;
        static_assert(sizeof(fn)==sizeof(address));
        std::memcpy(&fn,&address,sizeof(fn));
        return fn;
    }
};

using ContextNotify=void (*)(const char*,const void*,size_t,void*);
using BuildNotify=void (*)(Ptr,void*);
struct OpenCL {
    Library lib;
    Int (*platforms)(UInt,Ptr*,UInt*)=lib.resolve<Int(UInt,Ptr*,UInt*)>("clGetPlatformIDs");
    Int (*devices)(Ptr,Bits,UInt,Ptr*,UInt*)=lib.resolve<Int(Ptr,Bits,UInt,Ptr*,UInt*)>("clGetDeviceIDs");
    Int (*info)(Ptr,UInt,size_t,void*,size_t*)=lib.resolve<Int(Ptr,UInt,size_t,void*,size_t*)>("clGetDeviceInfo");
    using Context=Ptr(const std::intptr_t*,UInt,const Ptr*,ContextNotify,void*,Int*);
    Context* context=lib.resolve<Context>("clCreateContext");
    using Queue=Ptr(Ptr,Ptr,Bits,Int*);
    Queue* queue=lib.resolve<Queue>("clCreateCommandQueue");
    using Source=Ptr(Ptr,UInt,const char**,const size_t*,Int*);
    Source* source=lib.resolve<Source>("clCreateProgramWithSource");
    using Build=Int(Ptr,UInt,const Ptr*,const char*,BuildNotify,void*);
    Build* build=lib.resolve<Build>("clBuildProgram");
    using Log=Int(Ptr,Ptr,UInt,size_t,void*,size_t*);
    Log* log=lib.resolve<Log>("clGetProgramBuildInfo");
    using Kernel=Ptr(Ptr,const char*,Int*);
    Kernel* kernel=lib.resolve<Kernel>("clCreateKernel");
    using Buffer=Ptr(Ptr,Bits,size_t,void*,Int*);
    Buffer* buffer=lib.resolve<Buffer>("clCreateBuffer");
    using Arg=Int(Ptr,UInt,size_t,const void*);
    Arg* arg=lib.resolve<Arg>("clSetKernelArg");
    using Write=Int(Ptr,Ptr,UInt,size_t,size_t,const void*,UInt,const Ptr*,Ptr*);
    Write* write=lib.resolve<Write>("clEnqueueWriteBuffer");
    using Read=Int(Ptr,Ptr,UInt,size_t,size_t,void*,UInt,const Ptr*,Ptr*);
    Read* read=lib.resolve<Read>("clEnqueueReadBuffer");
    using Run=Int(Ptr,Ptr,UInt,const size_t*,const size_t*,const size_t*,UInt,const Ptr*,Ptr*);
    Run* run=lib.resolve<Run>("clEnqueueNDRangeKernel");
    using Release=Int(Ptr);
    Release* release_context=lib.resolve<Release>("clReleaseContext");
    Release* release_program=lib.resolve<Release>("clReleaseProgram");
    Release* release_kernel=lib.resolve<Release>("clReleaseKernel");
    Release* release_queue=lib.resolve<Release>("clReleaseCommandQueue");
    Release* release_mem=lib.resolve<Release>("clReleaseMemObject");

    struct Selection { Ptr platform,device; };
    Selection gpu() const {
        UInt count=0;
        if (platforms(0,nullptr,&count) || !count)
            throw std::runtime_error("OpenCL unavailable: no platform reported by the ICD loader");
        std::vector<Ptr> ids(count);
        if (platforms(count,ids.data(),nullptr)) throw std::runtime_error("OpenCL platform query failed");
        for (const auto platform:ids) {
            if (devices(platform,device_gpu,0,nullptr,&count) || !count) continue;
            std::vector<Ptr> candidates(count);
            if (devices(platform,device_gpu,count,candidates.data(),nullptr)) continue;
            for (auto id:candidates) {
                Bits precision=0;
                UInt active=0, can_compile=0;
                constexpr auto required=denorm|inf_nan|nearest;
                if (!info(id,available,sizeof(active),&active,nullptr) && active &&
                    !info(id,compiler,sizeof(can_compile),&can_compile,nullptr) && can_compile &&
                    !info(id,double_fp,sizeof(precision),&precision,nullptr) && (precision&required)==required)
                    return {platform,id};
            }
        }
        throw std::runtime_error("OpenCL unavailable: no active GPU with FP64, denormals and a kernel compiler");
    }
    std::string label(Ptr dev,UInt prop) const {
        char text[1024]{};
        if (info(dev,prop,sizeof(text)-1,text,nullptr)) return "unknown";
        return text;
    }
};

struct Resource {
    Ptr value=nullptr;
    OpenCL::Release* release;
    explicit Resource(OpenCL::Release* fn):release(fn) {}
    Resource(const Resource&)=delete;
    Resource& operator=(const Resource&)=delete;
    ~Resource() { if (value) release(value); }
    void require(Int status,const char* what) const {
        if (status || !value)
            throw std::runtime_error(std::string("OpenCL ")+what+" failed, code "+std::to_string(status));
    }
};

constexpr auto source_text=R"kernel(
#ifdef cl_khr_fp64
#pragma OPENCL EXTENSION cl_khr_fp64 : enable
#endif
#pragma OPENCL FP_CONTRACT OFF
__kernel void gravity(__global const double4* rows, __global double4* out,
                      const uint count, const double g, const double eps2) {
    const uint i=get_global_id(0);
    const double3 p=rows[i].xyz;
    double3 a=(double3)(0.0);
    for (uint j=0;j<count;++j) {
        const double4 source=rows[j];
        if (j==i || source.w==0.0) continue;
        const double3 d=source.xyz-p;
        const double r=sqrt(d.x*d.x+d.y*d.y+d.z*d.z+eps2);
        a+=d*(g/(r*r*r)*source.w);
    }
    out[i]=(double4)(a,0.0);
}
)kernel";

class GPU final: public Gravity {
    OpenCL api_;
    Resource context_{api_.release_context}, queue_{api_.release_queue}, program_{api_.release_program};
    Resource kernel_{api_.release_kernel}, in_{api_.release_mem}, out_{api_.release_mem};
public:
    explicit GPU(size_t n):Gravity(n) {
        const auto [platform,id]=api_.gpu();
        Int status=0;
        constexpr std::intptr_t context_platform=0x1084;
        const std::intptr_t properties[]{context_platform,reinterpret_cast<std::intptr_t>(platform),0};
        context_.value=api_.context(properties,1,&id,nullptr,nullptr,&status);
        context_.require(status,"context");
        queue_.value=api_.queue(context_.value,id,0,&status);
        queue_.require(status,"command queue");
        const char* text=source_text;
        program_.value=api_.source(context_.value,1,&text,nullptr,&status);
        program_.require(status,"program");
        if (api_.build(program_.value,1,&id,"-cl-std=CL1.2",nullptr,nullptr)) {
            char log[8192]{};
            api_.log(program_.value,id,build_log,sizeof(log)-1,log,nullptr);
            throw std::runtime_error(std::string("OpenCL FP64 kernel build failed: ")+log);
        }
        kernel_.value=api_.kernel(program_.value,"gravity",&status);
        kernel_.require(status,"kernel");
        const size_t size=std::max<size_t>(1,n)*sizeof(GravityRow);
        in_.value=api_.buffer(context_.value,mem_read_only,size,nullptr,&status);
        in_.require(status,"input buffer");
        out_.value=api_.buffer(context_.value,mem_write_only,size,nullptr,&status);
        out_.require(status,"output buffer");
        const auto count=static_cast<UInt>(n);
        if (api_.arg(kernel_.value,0,sizeof(Ptr),&in_.value) ||
            api_.arg(kernel_.value,1,sizeof(Ptr),&out_.value) ||
            api_.arg(kernel_.value,2,sizeof(count),&count))
            throw std::runtime_error("OpenCL kernel argument setup failed");
    }
    bool evaluate(double G,double eps2) noexcept override {
        const size_t n=rows.size();
        if (!n) return true;
        const size_t bytes=n*sizeof(GravityRow);
        // A blocking upload and download guarantee that a failed enqueue
        // cannot leave an operation borrowing host data across rollback.
        return !api_.arg(kernel_.value,3,sizeof(G),&G) &&
               !api_.arg(kernel_.value,4,sizeof(eps2),&eps2) &&
               !api_.write(queue_.value,in_.value,1,0,bytes,rows.data(),0,nullptr,nullptr) &&
               !api_.run(queue_.value,kernel_.value,1,nullptr,&n,nullptr,0,nullptr,nullptr) &&
               !api_.read(queue_.value,out_.value,1,0,bytes,accelerations.data(),0,nullptr,nullptr);
    }
};
} // namespace

std::string opencl_device() {
    OpenCL api;
    const auto id=api.gpu().device;
    return api.label(id,name)+" / "+api.label(id,driver);
}

std::unique_ptr<Gravity> create_opencl(std::size_t bodies) {
    return std::make_unique<GPU>(bodies);
}
} // namespace orbit::detail
