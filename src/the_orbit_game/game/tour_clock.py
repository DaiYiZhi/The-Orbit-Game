"""Exact cruise stops shared by targeting, reviewed previews and long paused steps."""
from __future__ import annotations

from bisect import bisect_right
import math
import numpy as np


WINDOW = 4*86400.


def next_stop(epoch, t, end, encounters):
    day = math.floor((t-epoch)/WINDOW)+1
    boundary = epoch+day*WINDOW
    if boundary <= t:
        boundary = epoch+(day+1)*WINDOW
    i = bisect_right(encounters,t)
    return min(boundary,end,encounters[i] if i<len(encounters) else end)


def cruise_is_clear(sampler, bodies, start, stop, knot_dt):
    """Exclude separated swept spheres over the *whole* accepted polynomial.

    Only the single spherical craft and kinematic Rail bodies are eligible.
    Inside each step and Hermite knot the relative position is a polynomial
    of degree <=9. Bound its variation from the left point with ten interior
    Chebyshev nodes (Lebesgue constant <3), plus both exact endpoint states.
    Every 1 s chord in a rejected interval lies in the same convex ball.
    An uncertain result always falls back to the ordinary Jolt sweep path.
    """
    ids = sampler.body_ids
    if (len(ids)>20 or ids[-1]!="SC-01" or any(bodies[k]["ship"] for k in ids[:-1])
            or bodies[ids[-1]]["port"] or bodies[ids[-1]]["extent"]!=bodies[ids[-1]]["radius"]):
        return False
    steps = sampler.core.trajectory_intervals()
    knots = np.arange((math.floor(start/knot_dt)+1)*knot_dt,stop,knot_dt)
    edges = np.unique(np.r_[start,steps[:,1],knots,stop])
    if len(edges)>1000 or edges[0]!=start or edges[-1]!=stop:
        return False
    dt = np.diff(edges)
    if np.min(dt)<.01:
        return False
    nodes = .5-.5*np.cos((np.arange(10)+.5)*math.pi/10.)
    sample = edges[:-1,None]+dt[:,None]*np.r_[0.,nodes,1.][None,:]
    sample[:,-1] = edges[1:]
    states = sampler.sample_trajectory(sample.ravel()).reshape(-1,12,len(ids),6)
    delta = states[:,:,-1:,:3]-states[:,:,:-1,:3]
    left = delta[:,0,:,:]
    change = np.max(np.abs(delta-left[:,None,:,:]),axis=1)
    radii = np.array([bodies[k]["radius"]+bodies[ids[-1]]["radius"] for k in ids[:-1]])
    # Extra factor and 100 m roundoff margin for the full Solar System scale.
    return bool(np.all(np.any(np.abs(left)>4.*change+radii[None,:,None]+100.,axis=2)))
