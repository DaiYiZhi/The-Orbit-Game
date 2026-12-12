#pragma once

// The docking pair shares one IAS15 time grid. The anchor and all ordinary
// spacecraft are inertial particles. The follower stores (x_f-x_a, v_f-v_a).
// Every outward-facing sample, including a retained trajectory, is inertial.
struct RelativePair {
    int32_t follower = -1, anchor = -1;

    bool active() const noexcept { return follower >= 0; }
    bool valid(unsigned count) const noexcept {
        return !active() || (unsigned(follower) < count && unsigned(anchor) < count && follower != anchor);
    }
    void state(const reb_simulation* sim, int32_t index, double* out) const noexcept {
        const auto& p = sim->particles[index];
        out[0]=p.x; out[1]=p.y; out[2]=p.z;
        out[3]=p.vx; out[4]=p.vy; out[5]=p.vz;
        if (index == follower) {
            const auto& a = sim->particles[anchor];
            out[0]+=a.x; out[1]+=a.y; out[2]+=a.z;
            out[3]+=a.vx; out[4]+=a.vy; out[5]+=a.vz;
        }
    }
    bool sample(const TrajectoryStep& step, int32_t index, double t, double* out) const noexcept {
        if (size_t(index) >= step.rows.size()) return false;
        step.sample(index, t, out);
        if (index == follower) {
            if (size_t(anchor) >= step.rows.size()) return false;
            double a[6];
            step.sample(anchor, t, a);
            for (size_t i=0; i<6; ++i) out[i] += a[i];
        }
        return true;
    }

    // Evaluate g(R-d)-g(R) without subtracting nearly equal accelerations.
    // R points from the anchor to the source, d from anchor to follower.
    // u = |R-d|^2/|R|^2 (including softening). Rationalize u^(-3/2)-1
    // using q=u-1 computed directly from d. For a distant follower use the
    // ordinary difference so small |R-d| cannot be rounded to zero in u.
    bool gravity(reb_simulation* sim, const Rail& rail) const noexcept {
        auto& d = sim->particles[follower];
        const auto& a = sim->particles[anchor];
        const double dd = d.x*d.x + d.y*d.y + d.z*d.z;
        double ax=0, ay=0, az=0;
        for (size_t i=0; i<rail.indices.size(); ++i) {
            const double* s = rail.states.data()+6*rail.indices[i];
            const double x=s[0]-a.x, y=s[1]-a.y, z=s[2]-a.z;
            const double r2=x*x+y*y+z*z+rail.eps2;
            const double mu=rail.g*rail.masses[i];
            const double inv = r2>0 ? 1./std::sqrt(r2) : 0.;
            const double k = mu*inv*inv*inv;
            if (dd < .0625*r2) {
                const double q = (dd-2.*(x*d.x+y*d.y+z*d.z))/r2;
                const double u = 1.+q, h = u*std::sqrt(u);
                const double alpha = -q*(1.+u+u*u)/(1.+h);
                const double scale = k/h;
                ax += scale*(alpha*x-d.x);
                ay += scale*(alpha*y-d.y);
                az += scale*(alpha*z-d.z);
            } else {
                const double sx=x-d.x, sy=y-d.y, sz=z-d.z;
                const double rr=sx*sx+sy*sy+sz*sz+rail.eps2;
                const double b = rr>0 ? 1./std::sqrt(rr) : 0.;
                const double j = mu*b*b*b;
                ax += j*sx-k*x; ay += j*sy-k*y; az += j*sz-k*z;
            }
        }
        if (!std::isfinite(ax) || !std::isfinite(ay) || !std::isfinite(az)) return false;
        d.ax+=ax; d.ay+=ay; d.az+=az;
        return true;
    }
};
