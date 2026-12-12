#pragma once
#include <array>
#include <cmath>
#include <stdexcept>

// Keep the low part through changes of inertial frame. One rounded SSB
// intermediate can lose almost a millimetre even in the outer solar system.
struct FrameScalar {
    double hi, lo;
    static FrameScalar sum(double x, double y) noexcept {
        const double s=x+y, b=s-x;
        return {s, (x-(s-b))+(y-b)}; // Knuth TwoSum
    }
    FrameScalar add(FrameScalar y) const noexcept {
        const auto a=sum(hi,y.hi), b=sum(lo,y.lo);
        const auto c=sum(a.lo,b.hi), d=sum(a.hi,c.hi);
        return sum(d.hi, d.lo+(c.lo+b.lo));
    }
    FrameScalar scale(double k) const noexcept {
        const double p=hi*k;
        return sum(p, std::fma(hi,k,-p)+lo*k);
    }
};

struct InertialFrame {
    double epoch=0;
    std::array<double,6> state{};
    InertialFrame() = default; // SSB
    InertialFrame(double t, const double* row) : epoch(t) {
        if (!std::isfinite(t) || !row) throw std::invalid_argument("invalid origin epoch or state");
        for (size_t j=0;j<6;++j) {
            if (!std::isfinite(row[j])) throw std::invalid_argument("invalid origin state");
            state[j]=row[j];
        }
    }
    double position(double value, size_t j, double t) const noexcept {
        const auto x=FrameScalar::sum(value,-state[j]);
        const auto dt=FrameScalar::sum(epoch,-t);
        if (x.lo==0 && dt.lo==0) return std::fma(dt.hi,state[j+3],x.hi);
        return x.add(dt.scale(state[j+3])).hi;
    }
    std::array<FrameScalar,6> shift(const InertialFrame& next, double t) const noexcept {
        std::array<FrameScalar,6> delta;
        const auto old_dt=FrameScalar::sum(t,-epoch);
        const auto new_dt=FrameScalar::sum(next.epoch,-t);
        for (size_t j=0;j<3;++j) {
            delta[j]=FrameScalar::sum(state[j],-next.state[j])
                .add(old_dt.scale(state[j+3])).add(new_dt.scale(next.state[j+3]));
            delta[j+3]=FrameScalar::sum(state[j+3],-next.state[j+3]);
        }
        return delta;
    }
};
