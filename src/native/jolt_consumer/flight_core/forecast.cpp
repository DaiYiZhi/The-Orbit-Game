#include "flight_core.h"
#include "plan.h"
#include "rail.h"

#include <algorithm>
#include <cmath>
#include <vector>

namespace {
constexpr size_t max_rows = 262144;

struct RelativeState {
    Vec p, v;
    double radius_sq, rate;

    RelativeState(const double* body, const double* center) noexcept
        : p{body[0]-center[0], body[1]-center[1], body[2]-center[2]},
          v{body[3]-center[3], body[4]-center[4], body[5]-center[5]},
          radius_sq(dot(p,p)), rate(radius_sq>0 ? norm(cross(p,v))/radius_sq : 0.) {}

    static double norm(Vec a) noexcept { return std::sqrt(dot(a,a)); }
    static double angle(Vec a, Vec b) noexcept {
        return std::atan2(norm(cross(a,b)), dot(a,b));
    }
    bool valid() const noexcept {
        return std::isfinite(radius_sq) && std::isfinite(rate) &&
               std::isfinite(v[0]) && std::isfinite(v[1]) && std::isfinite(v[2]);
    }
    double score(const RelativeState& next, double dt) const noexcept {
        // Endpoint directions alone cannot distinguish one full revolution
        // from no turn. Radial velocity changes also matter at periapsis.
        const double radius=std::sqrt(std::min(radius_sq,next.radius_sq));
        const double bend=radius>0 ? std::sqrt(dt*norm(plus(next.v,times(v,-1.)))/radius) : 0.;
        return std::max({angle(p,next.p),angle(v,next.v),dt*std::min(rate,next.rate),bend});
    }
};
}

int the_orbit_game_fc_forecast_open(int fd, size_t offset, size_t frames, size_t bodies,
        double dt, int hermite, double start, double end, void** handle) {
    if (!handle || (hermite!=0 && hermite!=1)) return 1;
    *handle=nullptr;
    try {
        // One mapping per table. A one-epoch FT3 append must not reparse
        // the whole body catalogue or reconstruct any interpolation caches.
        *handle=new Rail(fd,offset,frames,bodies,dt,0.,0.,nullptr,nullptr,0,hermite,start,end);
        return 0;
    } catch (const std::bad_alloc&) { return 3; }
      catch (...) { return 4; }
}

void the_orbit_game_fc_forecast_free(void* handle) {
    delete static_cast<Rail*>(handle);
}

int the_orbit_game_fc_forecast_rail(const void* handle, const double* times, size_t epochs,
        const int32_t* columns, size_t count, double scale, int tracks, double* out, size_t capacity) {
    if (!handle || (tracks!=0 && tracks!=1) || !std::isfinite(scale) ||
        !count || count>max_rows || epochs>max_rows/count || !columns ||
        (epochs && (!times || !out)) || epochs*count>capacity/(tracks ? 7 : 6)) return 1;
    const auto& rail=*static_cast<const Rail*>(handle);
    for (size_t j=0;j<count;++j)
        if (columns[j]<0 || size_t(columns[j])>=rail.bodies()) return 1;
    for (size_t i=0;i<epochs;++i) {
        the_orbit_game_rail::Interval q;
        if (!rail.interval(times[i],q)) return 5;
        for (size_t j=0;j<count;++j) {
            double* row=tracks ? out+7*(j*epochs+i) : out+6*(i*count+j);
            if (tracks) *row++=times[i];
            if (!rail.selected(q,columns[j],row)) return 5;
            for (int k=0;k<6;++k) {
                row[k]*=scale;
                if (!std::isfinite(row[k])) return 9;
            }
        }
    }
    return 0;
}

int the_orbit_game_fc_forecast_refine(const double* times, size_t epochs,
        const double* states, size_t bodies, const double* centers, size_t references,
        const int32_t* pairs, size_t count, double* out, size_t limit, size_t* written) {
    if (!written) return 1;
    *written=0;
    if (!times || !states || !centers || !pairs || !out || epochs<2 || epochs>=limit ||
        limit>8192 || !bodies || bodies>max_rows/epochs || !references ||
        references>max_rows/epochs || !count || count>bodies) return 1;
    for (size_t i=0;i<epochs;++i)
        if (!std::isfinite(times[i]) || (i && times[i]<times[i-1])) return 1;
    try {
        std::vector<double> scores(epochs-1,0.);
        for (size_t j=0;j<count;++j) {
            const size_t body=pairs[2*j], center=pairs[2*j+1];
            if (body>=bodies || center>=references) return 1;
            RelativeState current(states+6*body,centers+6*center);
            if (!current.valid()) return 9;
            for (size_t i=1;i<epochs;++i) {
                RelativeState next(states+6*(i*bodies+body),centers+6*(i*references+center));
                if (!next.valid()) return 9;
                const double value=current.score(next,times[i]-times[i-1]);
                if (!std::isfinite(value)) return 9;
                scores[i-1]=std::max(scores[i-1],value);
                current=next;
            }
        }
        std::vector<size_t> selected;
        for (size_t i=0;i<scores.size();++i)
            if (scores[i]>.45) selected.push_back(i);
        if (selected.empty()) return 0;
        const size_t room=limit-epochs;
        if (selected.size()>room) {
            std::partial_sort(selected.begin(),selected.begin()+room,selected.end(),
                [&](size_t a,size_t b){return scores[a]!=scores[b] ? scores[a]>scores[b] : a<b;});
            selected.resize(room);
            std::sort(selected.begin(),selected.end());
        }
        size_t n=0, cursor=0;
        for (size_t i=0;i<epochs;++i) {
            if (!n || out[n-1]!=times[i]) out[n++]=times[i];
            if (cursor<selected.size() && selected[cursor]==i) {
                const double mid=times[i]+(times[i+1]-times[i])*.5;
                if (mid>times[i] && mid<times[i+1]) out[n++]=mid;
                ++cursor;
            }
        }
        if (n>epochs) *written=n;
        return 0;
    } catch (...) { return 3; }
}
