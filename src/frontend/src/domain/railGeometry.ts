import { flattenHermite, hermiteAt, type TrailKnot } from "./hermiteTrail";
import type { RailWindow } from "./railWindow";

type Point = {x:number; y:number; z:number};
export interface RailGrid {
  grid: RailWindow;
  data: Float64Array;
  step: number;
}

/** Both grids have identical times. Always subtract the moving reference in
 * binary64 before tessellating. A change in focus is only a translation. */
function relativeKnot(track: RailGrid, reference: RailGrid | null, index: number): TrailKnot {
  const offset = index % track.grid.capacity * 7;
  const p = track.data, r = reference?.data;
  return {t:p[offset]!, x:p[offset+1]!-(r?.[offset+1] ?? 0), y:p[offset+2]!-(r?.[offset+2] ?? 0),
    z:p[offset+3]!-(r?.[offset+3] ?? 0), vx:p[offset+4]!-(r?.[offset+4] ?? 0),
    vy:p[offset+5]!-(r?.[offset+5] ?? 0), vz:p[offset+6]!-(r?.[offset+6] ?? 0)};
}

function endpoint(track: RailGrid, reference: RailGrid | null, time: number) {
  const {first,stop} = track.grid;
  const index = Math.max(first,Math.min(stop-2,Math.floor(time/track.step)));
  const a = relativeKnot(track,reference,index), b = relativeKnot(track,reference,index+1);
  return time === a.t ? a : time === b.t ? b : hermiteAt(a,b,time);
}

/** A bounded, flattened ring. Its absolute vertex numbers let the Worker port
 * describe a sliding slice without transferring the shared middle again. */
export class RailGeometry {
  private values: Float64Array;
  private capacity: number;
  readonly budget: number;
  private head = 0;
  private tail = 0;
  private nextKnot = 0;
  private lastGrid?: RailWindow;

  constructor(readonly reference: RailGrid | null, readonly tolerance: number, count: number) {
    this.budget = Math.max(4096,count);
    this.capacity = Math.min(this.budget,2*count);
    this.values = new Float64Array(this.capacity * 4);
  }

  private push(x: number, y: number, z: number, t: number) {
    if (this.tail-this.head === this.capacity) {
      const capacity = Math.min(this.budget,2*this.capacity);
      const larger = new Float64Array(capacity*4);
      for (let n=this.head; n<this.tail; n++) {
        const from = n%this.capacity*4;
        larger.set(this.values.subarray(from,from+4),n%capacity*4);
      }
      this.values = larger;
      this.capacity = capacity;
    }
    const i = this.tail++ % this.capacity * 4;
    this.values[i] = t;
    this.values[i+1] = x;
    this.values[i+2] = y;
    this.values[i+3] = z;
  }

  private bound(t: number, upper: boolean) {
    let lo = this.head, hi = this.tail;
    while (lo < hi) {
      const mid = Math.floor((lo+hi)/2);
      const at = this.values[mid%this.capacity*4]!;
      if (at < t || upper && at === t) lo = mid+1;
      else hi = mid;
    }
    return lo;
  }

  private extend(track: RailGrid, end: number) {
    // Leave the safety margin in FP64. A ten-hour refill should still cost
    // only one display step of tessellation per frame.
    const {first} = track.grid;
    const stop = Math.min(track.grid.stop,Math.max(first+2,Math.ceil(end/track.step)+1));
    if (this.lastGrid === track.grid && this.nextKnot >= stop) return;
    const start = relativeKnot(track,this.reference,first);
    this.head = this.bound(start.t,false);
    if (this.nextKnot <= first || this.head === this.tail ||
        this.tail-this.head + track.grid.stop-this.nextKnot > this.budget) {
      this.head = this.tail;
      this.push(start.x,start.y,start.z,start.t);
      this.nextKnot = first+1;
    }
    let a = relativeKnot(track,this.reference,this.nextKnot-1);
    const append = ([x,y,z]: [number,number,number], t: number) => this.push(x,y,z,t);
    while (this.nextKnot < stop) {
      const b = relativeKnot(track,this.reference,this.nextKnot++);
      // Reserve a slot for every remaining knot, even at high magnification.
      const room = this.budget - (this.tail-this.head) - (track.grid.stop-this.nextKnot);
      flattenHermite(a,b,this.tolerance,room,append);
      a = b;
    }
    this.lastGrid = track.grid;
  }

  project(track: RailGrid, start: number, end: number, focus: Point, scale: number, origin: number[]) {
    this.extend(track,end);
    const lo = this.bound(start,true), hi = this.bound(end,false);
    const points = new Float32Array((hi-lo+2)*3);
    let extent = 0, n = 0;
    const put = (x: number, y: number, z: number) => {
      x -= focus.x;
      y -= focus.y;
      z -= focus.z;
      extent = Math.max(extent,Math.abs(x),Math.abs(y),Math.abs(z));
      points[n++] = x*scale-origin[0]!;
      points[n++] = z*scale-origin[1]!;
      points[n++] = -y*scale-origin[2]!;
    };
    const a = endpoint(track,this.reference,start), b = endpoint(track,this.reference,end);
    put(a.x,a.y,a.z);
    for (let i=lo; i<hi; i++) {
      const j = i%this.capacity*4;
      put(this.values[j+1]!,this.values[j+2]!,this.values[j+3]!);
    }
    put(b.x,b.y,b.z);
    return {lines:[points],extent,firstVertex:lo};
  }
}
