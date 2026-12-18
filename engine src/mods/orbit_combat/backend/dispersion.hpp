#pragma once
#include "geometry.hpp"
#include <memory>

namespace combat {
struct Precision {
    double az=0.,el=0.,speed=0.; // one standard deviation, rad / rad / m/s
};
// Three columns of a square root of the spatial covariance, in world metres.
// They need not remain orthogonal or keep their original lengths.
using Cloud=std::array<Vec3,3>;
struct Spread {
    std::array<Row,6> samples{};
    static Spread launch(const Row& ship,Quaternion pose,Vec3 direction,double speed,Precision precision);
    void append(std::vector<BodySpec>& bodies,const string& prefix) const;
    void read(const State& flight,const string& prefix,std::size_t first);
    Cloud columns() const;
};
// Coordinates of rays in the original three independent unit-normal
// launch errors. A hit is an ellipse extruded along cross(u,v).
struct Footprint {
    Vec3 u{},v{};
    double x=0.,y=0.,a=0.,b=0.;
};
struct Projection {
    double major=0.,minor=0.,area=0.,fraction=0.;
    Vec3 axis1{},axis2{};
    Footprint footprint;
};
struct CoveredLines;
struct Coverage {
    std::vector<Footprint> shapes;
    std::shared_ptr<CoveredLines> cache;
    void clear() { shapes.clear(); cache.reset(); }
    std::size_t size() const {return shapes.size();}
};
// Fraction of the ORIGINAL salvo hitting this footprint and none of the
// previous ones. Append to the covered union only when new rays are lost.
double expose(Coverage& covered,const Projection& current);
Projection project(const Cloud& columns,Vec3 target_size,Quaternion pose,Vec3 travel,Vec3 offset);
} // namespace combat
