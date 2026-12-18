#include "dispersion.hpp"

namespace combat {
namespace {
// Slices live in standard-normal error coordinates, irrespective of the
// absolute position, speed and orientation of each encounter.
constexpr double tail=9.;
constexpr double inv_sqrt2=.7071067811865475244;
double density(double x) {return .39894228040143267794*std::exp(-.5*x*x);}
double mass(double lo,double hi) {
    if (lo>=hi) return 0.;
    if (lo>0.) return .5*(std::erfc(inv_sqrt2*lo)-std::erfc(inv_sqrt2*hi));
    if (hi<0.) return .5*(std::erfc(-inv_sqrt2*hi)-std::erfc(-inv_sqrt2*lo));
    return .5*(std::erf(inv_sqrt2*hi)-std::erf(inv_sqrt2*lo));
}
struct Pair {
    double x,y;
    Pair operator+(Pair s) const {return {x+s.x,y+s.y};}
    Pair operator*(double k) const {return {x*k,y*k};}
    double square() const {return x*x+y*y;}
    double det(Pair v) const {return x*v.y-y*v.x;}
};
struct Span {
    double lo,hi;
    bool empty() const {return lo>=hi;}
};
// Intersect |point + t * dir| <= 1 with the current slice. The determinant
// gives the perpendicular distance without subtracting two large squares.
Span clip(Pair point,Pair dir,Span slice) {
    const double d=dir.square();
    if (d<1.e-30) return point.square()<=1.?slice:Span{0.,0.};
    const double offset=dir.det(point),h=d-offset*offset;
    if (h<=0.) return {0.,0.};
    const double center=-(point.x*dir.x+point.y*dir.y)/d;
    const double half=std::sqrt(h)/d;
    return {std::max(slice.lo,center-half),std::min(slice.hi,center+half)};
}
Vec3 center(const Footprint& f) {return f.u*f.x+f.v*f.y;}
double radius(const Footprint& f,Vec3 axis) {
    return std::hypot(f.a*dot(f.u,axis),f.b*dot(f.v,axis));
}
bool separate(const Footprint& a,const Footprint& b,Vec3 offset,Vec3 axis) {
    return std::abs(dot(offset,axis))>=radius(a,axis)+radius(b,axis);
}
struct Mask {
    // Normalized coordinates of an earlier ellipse for a ray
    // current.u*x + current.v*y + cross(current.u,current.v)*z.
    Pair x,y,z,shift;
    Mask(const Footprint& old,const Footprint& current) {
        auto transform=[&](Vec3 v){return Pair{dot(old.u,v)/old.a,dot(old.v,v)/old.b};};
        x=transform(current.u);
        y=transform(current.v);
        z=transform(cross(current.u,current.v));
        shift={-old.x/old.a,-old.y/old.b};
    }
    bool contains(const Footprint& f) const {
        const auto p=x*f.x+y*f.y+shift;
        const auto a=x*f.a,b=y*f.b;
        const double aa=a.square(),bb=b.square(),ab=a.x*b.x+a.y*b.y;
        const double scale=std::sqrt(.5*(aa+bb+std::hypot(aa-bb,2.*ab)));
        return std::sqrt(p.square())+scale+tail*std::sqrt(z.square())<=1.+2.e-13;
    }
    // The envelope across all relevant longitudinal errors. Project the
    // current ellipse onto each earlier axis before doing any quadrature.
    bool outside(const Footprint& f) const {
        const auto c=x*f.x+y*f.y+shift;
        return std::abs(c.x)>1.+std::hypot(x.x*f.a,y.x*f.b)+tail*std::abs(z.x) ||
               std::abs(c.y)>1.+std::hypot(x.y*f.a,y.y*f.b)+tail*std::abs(z.y);
    }
};
void add_cut(std::vector<double>& xs,double value,Span bound) {
    if (value>bound.lo && value<bound.hi) xs.push_back(value);
}
void sort_cuts(std::vector<double>& xs) {
    std::sort(xs.begin(),xs.end());
    xs.erase(std::unique(xs.begin(),xs.end()),xs.end());
}
// Twelve-point Gaussian quadrature. The sine substitution removes the
// square-root endpoint singularities of a projected ellipse.
template<class F> double integrate(Span span,F f) {
    constexpr double node[]={.1252334085114689,.3678314989981802,.5873179542866175,
        .7699026741943047,.9041172563704749,.9815606342467192};
    constexpr double weight[]={.2491470458134028,.2334925365383548,.2031674267230659,
        .1600783285433462,.1069393259953184,.0471753363865118};
    const double center=.5*(span.lo+span.hi),width=.5*(span.hi-span.lo);
    double sum=0.;
    for (int i=0;i<6;++i) {
        const double t=node[i]*pi*.5,offset=width*std::sin(t);
        const double a=center-offset,b=center+offset;
        sum+=weight[i]*std::cos(t)*(density(a)*f(a)+density(b)*f(b));
    }
    return sum*width*pi*.5;
}
struct Slices {
    const Footprint& f;
    std::vector<Mask> masks;
    std::vector<Span> intervals;
    std::vector<double> cuts;
    explicit Slices(const Footprint& footprint):f(footprint) {}
    double strip(double x,double z) {
        const double q=(x-f.x)/f.a;
        const double width=f.b*std::sqrt(std::max(0.,1.-q*q));
        Span full{std::max(-tail,f.y-width),std::min(tail,f.y+width)};
        if (full.empty()) return 0.;
        intervals.clear();
        for (const auto& mask:masks) {
            auto hit=clip(mask.shift+mask.x*x+mask.z*z,mask.y,full);
            if (hit.empty()) continue;
            if (hit.lo<=full.lo && hit.hi>=full.hi) return 0.;
            intervals.push_back(hit);
        }
        // Integrate the complement of the union. Multiple foreground hulls
        // covering the same ray cannot spend the same round twice.
        if (intervals.size()>1)
            std::sort(intervals.begin(),intervals.end(),[](auto a,auto b){return a.lo<b.lo;});
        double open=0.,last=full.lo;
        for (auto band:intervals) {
            if (band.lo>last) open+=mass(last,band.lo);
            last=std::max(last,band.hi);
        }
        return open+mass(last,full.hi);
    }
    double refine(Span range,double z,double estimate,int depth) {
        const double mid=(range.lo+range.hi)*.5;
        const Span a{range.lo,mid},b{mid,range.hi};
        const auto fn=[&](double x){return strip(x,z);};
        const double left=integrate(a,fn),right=integrate(b,fn);
        if (depth==0 || std::abs(estimate-(left+right))<1.e-9) return left+right;
        return refine(a,z,left,depth-1)+refine(b,z,right,depth-1);
    }
    double plane(double z,bool flat=false) {
        const Span box{std::max(-tail,f.x-f.a),std::min(tail,f.x+f.a)};
        if (box.empty()) return 0.;
        cuts.clear();
        cuts.push_back(box.lo);cuts.push_back(box.hi);
        for (double v:{-4.,-2.,0.,2.,4.}) add_cut(cuts,v,box);
        add_cut(cuts,f.x,box);
        // Limit quadrature work for dense clusters. Every silhouette still
        // participates in the exact interval union on every retained slice.
        const bool dense=masks.size()>(flat?12u:3u);
        if (dense) {
            for (int k=1;k<8;++k) add_cut(cuts,box.lo+(box.hi-box.lo)*k/8.,box);
        } else for (const auto& m:masks) {
            const double d=m.x.det(m.y);
            if (std::abs(d)<1.e-12*m.x.square()+1.e-20) {
                // A nearly edge-on cylinder may cover an entire vertical
                // slice. Resolve these edges before integrating in x.
                for (double y:{f.y-f.b,f.y,f.y+f.b}) {
                    auto band=clip(m.shift+m.z*z+m.y*y,m.x,box);
                    if (band.empty()) continue;
                    add_cut(cuts,band.lo,box);add_cut(cuts,band.hi,box);
                }
                continue;
            }
            const double c=m.y.det(m.shift+m.z*z)/d,r=std::sqrt(m.y.square())/std::abs(d);
            add_cut(cuts,c-r,box);add_cut(cuts,c,box);add_cut(cuts,c+r,box);
        }
        sort_cuts(cuts);
        double visible=0.;
        for (std::size_t i=1;i<cuts.size();++i) {
            const Span range{cuts[i-1],cuts[i]};
            const double whole=integrate(range,[&](double x){return strip(x,z);});
            visible+=flat&&!dense?refine(range,z,whole,6):whole;
        }
        return visible;
    }
    double volume(double slope) {
        // A tiny change of plane is common on nearby, coasting targets.
        // Three-point Gauss-Hermite captures the first five normal moments.
        if (slope<=.002) {
            const auto side=std::sqrt(3.);
            return (plane(-side)+4.*plane(0.)+plane(side))/6.;
        }
        // Parallel crossings need just one plane. Tilted footprints share
        // a third normal variate. Subdivide it at projected tangencies.
        std::vector<double> longitudinal{-tail,-4.,-2.,0.,2.,4.,tail};
        if (masks.size()<=3) for (const auto& m:masks) if (m.z.square()>1.e-16) {
            for (Pair offset:{Pair{0.,0.},{f.a,0.},{-f.a,0.},{0.,f.b},{0.,-f.b}}) {
                auto interval=clip(m.shift+m.x*(f.x+offset.x)+m.y*(f.y+offset.y),m.z,{-tail,tail});
                if (interval.empty()) continue;
                add_cut(longitudinal,interval.lo,{-tail,tail});
                add_cut(longitudinal,interval.hi,{-tail,tail});
            }
        }
        sort_cuts(longitudinal);
        double result=0.;
        for (std::size_t i=1;i<longitudinal.size();++i)
            result+=integrate({longitudinal[i-1],longitudinal[i]},[&](double z){return plane(z);});
        return result;
    }
};

// Allocate a reusable quadrature rule only for crowded crossings. Its
// nodes are normal-weighted LINES in launch space, not individual rounds.
// Along each line the Gaussian integral is analytic. A line's covered
// intervals are sorted and disjoint, so insertion returns only new fluence.
struct Band {
    double lo,hi,before,after;
};
double absorb(std::vector<Band>& intervals,Span added,double size) {
    auto begin=std::lower_bound(intervals.begin(),intervals.end(),added.lo,
        [](const auto& band,double value){return band.hi<value;});
    const auto cdf=[](double x){return .5*std::erfc(-x*inv_sqrt2);};
    if (begin==intervals.end() || begin->lo>added.hi) {
        const auto before=cdf(added.lo);
        intervals.insert(begin,{added.lo,added.hi,before,before+size});
        return size;
    }
    if (begin->lo<=added.lo && begin->hi>=added.hi) return 0.;
    auto end=begin;
    double old=0.;
    while (end!=intervals.end() && end->lo<=added.hi) {
        old+=end->after-end->before;
        ++end;
    }
    const auto& last=*(end-1);
    Band combined{std::min(added.lo,begin->lo),std::max(added.hi,last.hi),
                  added.lo<begin->lo?cdf(added.lo):begin->before,
                  added.hi>last.hi?cdf(added.hi):last.after};
    *begin=combined;
    intervals.erase(begin+1,end);
    return std::clamp(combined.after-combined.before-old,0.,size);
}
constexpr int lines=2048;
const std::array<Pair,lines>& nodes() {
    static const auto rule=[]() {
        std::array<Pair,lines> out;
        for (int i=0;i<lines;++i) {
            const double angle=i*2.39996322972865332;
            const double r=std::sqrt(-2.*std::log((i+.5)/lines));
            out[i]={r*std::cos(angle),r*std::sin(angle)};
        }
        return out;
    }();
    return rule;
}
} // namespace

struct CoveredLines {
    Footprint frame;
    std::array<std::vector<Band>,lines> intervals;
    explicit CoveredLines(const Footprint& f):frame(f) {}
    std::pair<double,double> append(const Footprint& f) {
        const Mask m(f,frame);
        const auto& points=nodes();
        double visible=0.,total=0.;
        for (int i=0;i<lines;++i) {
            const auto xy=points[i];
            const auto band=clip(m.shift+m.x*xy.x+m.z*xy.y,m.y,{-tail,tail});
            if (band.empty()) continue;
            const double size=mass(band.lo,band.hi);
            total+=size;
            visible+=absorb(intervals[i],band,size);
        }
        return {visible/lines,total/lines};
    }
};

double expose(Coverage& coverage,const Projection& current) {
    if (current.fraction<=0.) return 0.;
    const auto& f=current.footprint;
    auto& covered=coverage.shapes;
    if (covered.empty()) {
        covered.push_back(f);
        return current.fraction;
    }
    const auto normal=cross(f.u,f.v),origin=center(f);
    Slices slices(f);
    double slope=0.;
    for (const auto& previous:covered) {
        const auto delta=center(previous)-origin;
        const auto common=cross(normal,cross(previous.u,previous.v));
        const double d=dot(common,common);
        if (d>1.e-24) {
            if (separate(f,previous,delta,common)) continue;
        } else if (dot(delta,delta)>0. && separate(f,previous,delta,delta)) continue;
        Mask m(previous,f);
        if (m.outside(f)) continue;
        if (m.contains(f)) return 0.;
        slope=std::max(slope,m.z.square());
        slices.masks.push_back(m);
    }
    const bool dense=slices.masks.size()>=(slope>4.e-6?3u:12u);
    double open=current.fraction;
    bool resolved=slices.masks.empty();
    if (dense && !coverage.cache && open>=.005) {
        coverage.cache=std::make_shared<CoveredLines>(f);
        for (const auto& old:covered) coverage.cache->append(old);
    }
    if (coverage.cache) {
        // A deployment trial shares the old coverage until the first hit.
        if (!coverage.cache.unique()) coverage.cache=std::make_shared<CoveredLines>(*coverage.cache);
        const auto [fresh,total]=coverage.cache->append(f);
        // Only use the accelerated rule when it resolves the receiving hull.
        // Small silhouettes and edge-on projections keep local quadrature.
        if (dense && open>=.005 && std::abs(total-open)<.04*open) {
            open=std::clamp(fresh,0.,open);
            resolved=true;
        }
    }
    if (!resolved) open=std::clamp(slope>1.e-16?slices.volume(std::sqrt(slope)):slices.plane(0.,true),0.,open);
    if (open>0. || coverage.cache) covered.push_back(f);
    return open;
}
} // namespace combat
