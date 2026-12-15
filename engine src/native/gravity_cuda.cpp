#include "gravity.hpp"

#include <algorithm>
#include <cstdio>
#include <cstring>
#include <stdexcept>

#ifdef _WIN32
#include <windows.h>
#else
#include <dlfcn.h>
#endif

namespace orbit::detail {
namespace {
// The only platform dependency is the 64-bit NVIDIA driver ABI. Never use
// a primary context or change the current context of a calling application.
using Handle=void*;
using Address=std::uint64_t;
static_assert(sizeof(Handle)==8);

struct Library {
#ifdef _WIN32
    HMODULE module=LoadLibraryExW(L"nvcuda.dll",nullptr,LOAD_LIBRARY_SEARCH_SYSTEM32);
    ~Library() { if (module) FreeLibrary(module); }
#else
    Handle module=dlopen("libcuda.so.1",RTLD_LOCAL|RTLD_NOW);
    ~Library() { if (module) dlclose(module); }
#endif
    template<class F>
    F* resolve(const char* name) const {
        if (!module) throw std::runtime_error("CUDA unavailable: NVIDIA driver library not found");
#ifdef _WIN32
        const auto symbol=GetProcAddress(module,name);
#else
        const auto symbol=dlsym(module,name);
#endif
        if (!symbol) throw std::runtime_error(std::string("CUDA unavailable: missing ")+name);
        F* fn;
        static_assert(sizeof(fn)==sizeof(symbol));
        std::memcpy(&fn,&symbol,sizeof(fn));
        return fn;
    }
};

struct Driver {
    Library lib;
    using Launch=int(Handle,unsigned,unsigned,unsigned,unsigned,unsigned,unsigned,
                     unsigned,Handle,void**,void**);
    const char* failure(int code) const noexcept {
        const char* message=nullptr;
        error_string(code,&message);
        return message ? message : "unknown CUDA error";
    }
    void check(int code,const char* operation,bool probing=false) const {
        if (code)
            throw std::runtime_error(std::string(probing?"CUDA unavailable: ":"CUDA ")+operation+
                                     " failed ("+std::to_string(code)+"): "+failure(code));
    }
    using Code=int(int,const char**);
    Code* error_string=lib.resolve<Code>("cuGetErrorString");
    int (*init)(unsigned)=lib.resolve<int(unsigned)>("cuInit");
    int (*version)(int*)=lib.resolve<int(int*)>("cuDriverGetVersion");
    int (*count)(int*)=lib.resolve<int(int*)>("cuDeviceGetCount");
    int (*device)(int*,int)=lib.resolve<int(int*,int)>("cuDeviceGet");
    int (*name)(char*,int,int)=lib.resolve<int(char*,int,int)>("cuDeviceGetName");
    int (*attribute)(int*,int,int)=lib.resolve<int(int*,int,int)>("cuDeviceGetAttribute");
    int (*create)(Handle*,unsigned,int)=lib.resolve<int(Handle*,unsigned,int)>("cuCtxCreate_v2");
    int (*destroy)(Handle)=lib.resolve<int(Handle)>("cuCtxDestroy_v2");
    int (*push)(Handle)=lib.resolve<int(Handle)>("cuCtxPushCurrent_v2");
    int (*pop)(Handle*)=lib.resolve<int(Handle*)>("cuCtxPopCurrent_v2");
    int (*load)(Handle*,const void*)=lib.resolve<int(Handle*,const void*)>("cuModuleLoadData");
    int (*function)(Handle*,Handle,const char*)=lib.resolve<int(Handle*,Handle,const char*)>("cuModuleGetFunction");
    int (*allocate)(Address*,size_t)=lib.resolve<int(Address*,size_t)>("cuMemAlloc_v2");
    int (*upload)(Address,const void*,size_t)=lib.resolve<int(Address,const void*,size_t)>("cuMemcpyHtoD_v2");
    int (*download)(void*,Address,size_t)=lib.resolve<int(void*,Address,size_t)>("cuMemcpyDtoH_v2");
    Launch* launch=lib.resolve<Launch>("cuLaunchKernel");

    int select() const {
        check(init(0),"initialization",true);
        int n=0;
        check(count(&n),"device enumeration",true);
        for (int i=0;i<n;++i) {
            int gpu=0,major=0;
            // CU_DEVICE_ATTRIBUTE_COMPUTE_CAPABILITY_MAJOR = 75.
            if (!device(&gpu,i) && !attribute(&major,75,gpu) && major>=6) return gpu;
        }
        throw std::runtime_error("CUDA unavailable: requires an FP64 GPU of compute capability 6.0 or newer");
    }
};

const Driver& driver() {
    static const Driver instance;
    return instance;
}

// Each thread owns one target and visits the sources in their stored order.
// Explicit rounding prevents contractions and reciprocal approximations.
// The fourth scalar is gravitational mass on input and zero on output.
constexpr auto ptx=R"ptx(
.version 6.0
.target sm_60
.address_size 64
.visible .entry orbit_direct(
    .param .u64 positions,
    .param .u64 results,
    .param .u32 count,
    .param .f64 gravity,
    .param .f64 eps2
) {
    .reg .pred %p;
    .reg .b32 %r<6>;
    .reg .b64 %a<6>;
    .reg .f64 %d<20>;
    ld.param.u32 %r0, [count];
    mov.u32 %r1, %ctaid.x;
    mov.u32 %r2, %ntid.x;
    mov.u32 %r3, %tid.x;
    mad.lo.u32 %r4, %r1, %r2, %r3;
    setp.ge.u32 %p, %r4, %r0;
    @%p bra done;
    ld.param.u64 %a0, [positions];
    ld.param.u64 %a1, [results];
    ld.param.f64 %d0, [gravity];
    ld.param.f64 %d1, [eps2];
    mul.wide.u32 %a2, %r4, 32;
    add.u64 %a3, %a0, %a2;
    add.u64 %a4, %a1, %a2;
    ld.global.v2.f64 {%d2,%d3}, [%a3];
    ld.global.f64 %d4, [%a3+16];
    mov.f64 %d5, 0d0000000000000000;
    mov.f64 %d6, %d5;
    mov.f64 %d7, %d5;
    mov.u32 %r5, 0;
source_loop:
    setp.eq.u32 %p, %r4, %r5;
    @%p bra next_source;
    ld.global.v2.f64 {%d8,%d9}, [%a0];
    ld.global.v2.f64 {%d10,%d11}, [%a0+16];
    setp.eq.f64 %p, %d11, 0d0000000000000000;
    @%p bra next_source;
    sub.rn.f64 %d8, %d8, %d2;
    sub.rn.f64 %d9, %d9, %d3;
    sub.rn.f64 %d10, %d10, %d4;
    mul.rn.f64 %d12, %d8, %d8;
    mul.rn.f64 %d13, %d9, %d9;
    mul.rn.f64 %d14, %d10, %d10;
    add.rn.f64 %d12, %d12, %d13;
    add.rn.f64 %d12, %d12, %d14;
    add.rn.f64 %d12, %d12, %d1;
    sqrt.rn.f64 %d13, %d12;
    mul.rn.f64 %d14, %d13, %d13;
    mul.rn.f64 %d14, %d14, %d13;
    div.rn.f64 %d15, %d0, %d14;
    mul.rn.f64 %d15, %d15, %d11;
    mul.rn.f64 %d16, %d15, %d8;
    mul.rn.f64 %d17, %d15, %d9;
    mul.rn.f64 %d18, %d15, %d10;
    add.rn.f64 %d5, %d5, %d16;
    add.rn.f64 %d6, %d6, %d17;
    add.rn.f64 %d7, %d7, %d18;
next_source:
    add.u64 %a0, %a0, 32;
    add.u32 %r5, %r5, 1;
    setp.lt.u32 %p, %r5, %r0;
    @%p bra source_loop;
    mov.f64 %d19, 0d0000000000000000;
    st.global.v2.f64 [%a4], {%d5,%d6};
    st.global.v2.f64 [%a4+16], {%d7,%d19};
done:
    ret;
}
)ptx";

// cuCtxDestroy releases all allocations and modules in the private context,
// including after failed initialization. During setup it also restores the
// previous stack entry if the newly created context is still current.
struct Context {
    const Driver& api;
    Handle value=nullptr;
    explicit Context(const Driver& d):api(d) {
        const int gpu=api.select();
        api.check(api.create(&value,0,gpu),"context creation");
    }
    Context(const Context&)=delete;
    Context& operator=(const Context&)=delete;
    ~Context() { if (value) api.destroy(value); }
};

class CudaGravity final : public Gravity {
    const Driver& api_=driver();
    Context context_{api_};
    Handle function_=nullptr;
    Address input_=0,output_=0;
public:
    explicit CudaGravity(size_t count):Gravity(count) {
        Handle module=nullptr;
        api_.check(api_.load(&module,ptx),"PTX JIT compilation");
        api_.check(api_.function(&function_,module,"orbit_direct"),"kernel lookup");
        const auto bytes=std::max<size_t>(1,count)*sizeof(GravityRow);
        api_.check(api_.allocate(&input_,bytes),"input allocation");
        api_.check(api_.allocate(&output_,bytes),"output allocation");
        Handle popped=nullptr;
        api_.check(api_.pop(&popped),"initialization context pop");
    }
    bool evaluate(double G,double eps2) noexcept override {
        unsigned count=static_cast<unsigned>(rows.size());
        if (!count) return true;
        void* args[]{&input_,&output_,&count,&G,&eps2};
        const auto bytes=rows.size()*sizeof(GravityRow);
        int code=api_.push(context_.value);
        if (!code) {
            code=api_.upload(input_,rows.data(),bytes);
            if (!code) code=api_.launch(function_,(count+127)/128,1,1,128,1,1,0,nullptr,args,nullptr);
            if (!code) code=api_.download(accelerations.data(),output_,bytes);
            Handle popped=nullptr;
            const int released=api_.pop(&popped);
            if (!code) code=released;
        }
        if (code) std::fprintf(stderr,"CUDA gravity evaluation failed (%d): %s\n",code,api_.failure(code));
        return !code;
    }
};
} // namespace

std::string cuda_device() {
    const auto& api=driver();
    const auto dev=api.select();
    int version=0;
    char model[256]{};
    api.check(api.name(model,sizeof(model)-1,dev),"device name",true);
    api.check(api.version(&version),"driver version",true);
    return std::string(model)+" / CUDA "+std::to_string(version/1000)+"."+std::to_string((version%1000)/10);
}

std::unique_ptr<Gravity> create_cuda(std::size_t bodies) {
    return std::make_unique<CudaGravity>(bodies);
}
} // namespace orbit::detail
