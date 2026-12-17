#include "kernel.hpp"
#include "mapped_rail.hpp"

#ifdef _WIN32
#include "sha256.hpp"
#include <io.h>
#else
#include <openssl/evp.h>
#include <unistd.h>
#endif
#include <fcntl.h>
#include <cerrno>
#include <mutex>
#include <system_error>

namespace orbit::detail {
namespace {
using the_orbit_game_rail::Json;
using the_orbit_game_rail::Metadata;
constexpr std::size_t header_limit = 4*1024*1024;
constexpr double gravitational_constant = 6.67430e-11;

#ifdef _WIN32
using FileStat=struct _stat64;
#else
using FileStat=struct stat;
#endif

class Reader {
#ifdef _WIN32
    orbit::platform::Sha256 sha_;
#else
    std::unique_ptr<EVP_MD_CTX,decltype(&EVP_MD_CTX_free)> sha_{EVP_MD_CTX_new(), EVP_MD_CTX_free};
#endif
    int fd_;
public:
    explicit Reader(const std::filesystem::path& path) {
#ifdef _WIN32
        if (path.native().find(L'\0')!=std::wstring::npos)
            throw std::invalid_argument("Invalid Rail filename");
        // Permit atomic replacement by the producer, never in-place mutation.
        const auto file=CreateFileW(path.c_str(),GENERIC_READ,FILE_SHARE_READ|FILE_SHARE_DELETE,
                                    nullptr,OPEN_EXISTING,FILE_ATTRIBUTE_NORMAL,nullptr);
        if (file==INVALID_HANDLE_VALUE)
            throw std::system_error(GetLastError(),std::system_category(),"Cannot open Rail");
        fd_=_open_osfhandle(reinterpret_cast<intptr_t>(file),_O_RDONLY|_O_BINARY|_O_NOINHERIT);
        if (fd_<0) CloseHandle(file);
#else
        if (!sha_ || EVP_DigestInit_ex(sha_.get(), EVP_sha256(), nullptr)!=1)
            throw std::runtime_error("Unable to initialize SHA-256");
        fd_=open(path.c_str(), O_RDONLY | O_CLOEXEC | O_NONBLOCK);
#endif
        if (fd_<0) throw std::system_error(errno,std::generic_category(),"Cannot open Rail");
    }
    Reader(const Reader&)=delete;
    Reader& operator=(const Reader&)=delete;
    ~Reader() {
#ifdef _WIN32
        _close(fd_);
#else
        close(fd_);
#endif
    }
    int fd() const { return fd_; }
#ifdef _WIN32
    bool same_file(const Reader& other) const {
        BY_HANDLE_FILE_INFORMATION a{},b{};
        return GetFileInformationByHandle(reinterpret_cast<HANDLE>(_get_osfhandle(fd_)),&a) &&
               GetFileInformationByHandle(reinterpret_cast<HANDLE>(_get_osfhandle(other.fd_)),&b) &&
               (a.nFileIndexLow || a.nFileIndexHigh) && a.dwVolumeSerialNumber==b.dwVolumeSerialNumber &&
               a.nFileIndexLow==b.nFileIndexLow && a.nFileIndexHigh==b.nFileIndexHigh;
    }
#endif
    FileStat info() const {
        FileStat st{};
#ifdef _WIN32
        if (_fstat64(fd_,&st)!=0) throw std::system_error(errno,std::generic_category(),"Cannot stat Rail");
        if ((st.st_mode&_S_IFMT)!=_S_IFREG || st.st_size<12) throw std::invalid_argument("Expected a Rail file");
#else
        if (fstat(fd_,&st)!=0) throw std::system_error(errno,std::generic_category(),"Cannot stat Rail");
        if (!S_ISREG(st.st_mode) || st.st_size<12) throw std::invalid_argument("Expected a Rail file");
#endif
        return st;
    }
    void consume(void* buffer, size_t n) {
        auto* p=static_cast<char*>(buffer);
        size_t used=0;
        while (used<n) {
#ifdef _WIN32
            const auto got=_read(fd_,p+used,static_cast<unsigned>(n-used));
#else
            const auto got=read(fd_,p+used,n-used);
#endif
            if (got<0 && errno==EINTR) continue;
            if (got<0) throw std::system_error(errno,std::generic_category(),"Cannot read Rail");
            if (!got) throw std::invalid_argument("Truncated Rail file");
            used+=static_cast<size_t>(got);
        }
#ifdef _WIN32
        sha_.update(buffer,n);
#else
        if (EVP_DigestUpdate(sha_.get(),buffer,n)!=1) throw std::runtime_error("Rail SHA-256 update failed");
#endif
    }
    std::string digest() {
#ifdef _WIN32
        return sha_.finish();
#else
        unsigned char hash[EVP_MAX_MD_SIZE];
        unsigned int n=0;
        if (EVP_DigestFinal_ex(sha_.get(),hash,&n)!=1 || n!=32)
            throw std::runtime_error("Rail SHA-256 unavailable");
        constexpr char hex[]="0123456789abcdef";
        std::string result;
        result.reserve(64);
        for (unsigned i=0;i<n;++i) {
            result+=hex[hash[i]>>4];
            result+=hex[hash[i]&15];
        }
        return result;
#endif
    }
};

bool unchanged(const FileStat& a, const FileStat& b) {
    return a.st_dev==b.st_dev && a.st_ino==b.st_ino && a.st_size==b.st_size &&
#ifdef _WIN32
        a.st_mtime==b.st_mtime && a.st_ctime==b.st_ctime;
#else
        a.st_mtim.tv_sec==b.st_mtim.tv_sec && a.st_mtim.tv_nsec==b.st_mtim.tv_nsec &&
        a.st_ctim.tv_sec==b.st_ctim.tv_sec && a.st_ctim.tv_nsec==b.st_ctim.tv_nsec;
#endif
}

int spice_id(const Json& row) {
    if (!row.object.count("spice_target")) return -1;
    const auto& target=row.at("spice_target");
    if (target.kind=='d' && target.integer && target.number>=1 && target.number<=999)
        return static_cast<int>(target.number);
    if (target.kind=='s') {
        const auto& text=target.string();
        int id=0;
        const auto end=text.data()+text.size();
        const auto parsed=std::from_chars(text.data(),end,id);
        if (parsed.ec==std::errc{} && parsed.ptr==end) return id;
    }
    return -1;
}
} // namespace

bool RailData::sample_si(double t) const noexcept {
    if (metres==1.) return source->sample(t);
    // A Rail cache hit returns its existing buffer. Never scale that buffer
    // twice when IAS15 asks for the same epoch on successive iterations.
    if (source->cached(t)) return true;
    if (!source->sample(t)) return false;
    for (auto& x:source->states) {
        x*=metres;
        if (!std::isfinite(x)) {
            source->invalidate();
            return false;
        }
    }
    return true;
}

// Keep the original descriptor open for the lifetime of the mapping. On
// Windows this also retains the deny-write share mode. A new open must still
// select the same file (including after atomic replacement), version and pin.
struct VerifiedRail {
    std::shared_ptr<Reader> file;
    FileStat stamp;
    RailData prototype;

    bool matches(const Reader& other,const FileStat& current,const WorldSpec& spec) const {
        if (prototype.digest!=spec.rail_sha256 || !unchanged(stamp,current)) return false;
#ifdef _WIN32
        return file->same_file(other);
#else
        (void)other;
        return current.st_ino!=0;
#endif
    }
};

static RailData verify(Reader& file,const FileStat& before,const WorldSpec& spec) {
    char prefix[12];
    file.consume(prefix,sizeof(prefix));
    uint32_t length;
    std::memcpy(&length,prefix+8,4);
    if (!the_orbit_game_rail::matches_magic(prefix,true) || !length || length>header_limit)
        throw std::invalid_argument("Expected a bounded Hermite Rail v2 header");
    std::string header(length,'\0');
    file.consume(header.data(),header.size());
    const Metadata meta(header);
    const auto& units=meta.json.at("units");
    const auto scale=[](const std::string& unit) {
        if (unit=="m") return 1.;
        if (unit=="cm") return .01;
        if (unit=="km") return 1000.;
        throw std::invalid_argument("Unknown Rail length unit");
    };
    const double metres=scale(units.at("position").string());
    const double radius_scale=units.object.count("radius")?scale(units.at("radius").string()):metres;
    const size_t offset=sizeof(prefix)+length;
    if (meta.bodies>INT32_MAX || meta.frames>(std::numeric_limits<size_t>::max()-offset)/48/meta.bodies ||
        static_cast<uint64_t>(before.st_size)!=offset+meta.bodies*meta.frames*48)
        throw std::invalid_argument("Invalid Rail payload size");

    // Hash the complete descriptor and its FP64 data before exposing any row.
    std::array<double,32768> block;
    for (size_t left=6*meta.frames*meta.bodies; left;) {
        const auto n=std::min(block.size(),left);
        file.consume(block.data(),n*sizeof(double));
        for (size_t j=0;j<n;++j) if (!std::isfinite(block[j]*metres))
            throw std::invalid_argument("Non-finite Rail state");
        left-=n;
    }
    RailData result;
    result.metres=metres;
    result.digest=file.digest();
    if (!spec.rail_sha256.empty() && result.digest!=spec.rail_sha256)
        throw std::invalid_argument("Rail SHA-256 mismatch");
    result.start=meta.start;
    result.end=meta.end;
    result.dt=meta.dt;
    const auto& rows=meta.json.at("bodies").array;
    std::set<int> targets;
    for (const auto& row:rows) targets.insert(spice_id(row));
    std::vector<int32_t> indices;
    std::vector<double> weights;
    for (const auto& row:rows) {
        BodySpec body;
        body.id=row.at("body_id").string();
        if (row.object.count("mass_kg")) body.gravity_mass_kg=row.at("mass_kg").numeric();
        body.inertial_mass_kg=body.gravity_mass_kg;
        if (body.gravity_mass_kg>0) {
            indices.push_back(static_cast<int32_t>(result.bodies.size()));
            weights.push_back(body.gravity_mass_kg);
        }
        const int id=spice_id(row);
        // A barycentre proxy has no second surface when the body is present.
        const bool proxy=id>=1 && id<=9 && targets.count(100*id+99);
        if (!proxy && row.object.count("radius")) body.radius_m=row.at("radius").numeric()*radius_scale;
        result.bodies.push_back(std::move(body));
    }
    if (!unchanged(before,file.info())) throw std::runtime_error("Rail changed during validation");
    result.source=std::make_shared<Rail>(file.fd(),offset,meta.frames,meta.bodies,meta.dt,
            gravitational_constant,0.,indices.data(),weights.data(),indices.size(),
            true,meta.start,meta.end);
    if (!unchanged(before,file.info())) throw std::runtime_error("Rail changed during mapping");
    return result;
}

RailData load_rail(const WorldSpec& spec) {
    // Bounded, non-owning reuse across live worlds. Never trust a pathname or
    // skip validation of an unpinned input. Hashing a miss holds no global lock.
    static std::mutex mutex;
    static std::weak_ptr<const VerifiedRail> last;
    auto file=std::make_shared<Reader>(spec.rail_path);
    const auto before=file->info();
    std::shared_ptr<const VerifiedRail> backing;
    if (!spec.rail_sha256.empty()) {
        std::lock_guard<std::mutex> lock(mutex);
        backing=last.lock();
    }
    if (!backing || !backing->matches(*file,before,spec)) {
        backing=std::make_shared<VerifiedRail>(VerifiedRail{file,before,verify(*file,before,spec)});
        std::lock_guard<std::mutex> lock(mutex);
        last=backing;
    }
    auto result=backing->prototype;
    result.backing=std::move(backing);
    InertialFrame frame;
    if (spec.origin) {
        Row values;
        std::copy_n(spec.origin->position_ssb_m.begin(),3,values.begin());
        std::copy_n(spec.origin->velocity_ssb_m_s.begin(),3,values.begin()+3);
        // Rebase in the native knot units before Hermite interpolation.
        for (auto& x:values) x/=result.metres;
        frame=InertialFrame(spec.origin->epoch_s,values.data());
    }
    // The default InertialFrame is SSB. Only the immutable mapping is shared.
    result.source=std::make_shared<Rail>(*result.source,frame);
    result.source->eps2=spec.softening_m*spec.softening_m;
    if (!unchanged(before,file->info())) throw std::runtime_error("Rail changed during mapping");
    return result;
}
} // namespace orbit::detail
