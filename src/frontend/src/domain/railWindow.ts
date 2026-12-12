/** Negotiated Rail ephemeris. Row addresses are absolute grid indices modulo
 * capacity. A fresh generation owns separate storage, including after a seek. */
export const RAIL_WINDOW_FORMAT = "cde2.rail-window.v1";
export const RAIL_WINDOW_MAGIC = "CDE2FT3\0";

export interface RailWindow {
  generation: string;
  first: number;
  stop: number;
  append: number;
  capacity: number;
  limit: number;
}

type WireTrack = {idx: number; id: string; kind: string; offset: number; count: number};
type WindowHeader = {rail_window: RailWindow; dt: number; t0: number; horizon: number; trails: WireTrack[]};
type Track = Record<string, any>;
const ROW = 7;

/** Validate even the last row before touching a ring used by the viewer.
 * A null result means this client needs a fresh, independent baseline. */
export function applyRailWindow(header: WindowHeader, data: Float64Array, previous: Map<string, Track>) {
  const w = header.rail_window;
  const {first, stop, append, capacity, generation, limit} = w;
  const reset = first === append;
  if (![first, stop, append, capacity].every(Number.isSafeInteger) ||
      !(first >= 0 && first <= append && append <= stop && stop-first >= 2 && stop-first <= capacity && capacity <= 8192) ||
      typeof generation !== "string" || !generation || generation.length > 64 ||
      ![header.dt, header.t0, header.horizon, limit].every(Number.isFinite) ||
      header.dt <= 0 || header.horizon <= 0 || first*header.dt > header.t0 ||
      header.t0 > Math.min(limit,(stop-1)*header.dt)) throw Error("Invalid Rail window");
  const seen = new Set<number>();
  let rows = 0, resident = 0, fixed = 0;
  let missing = !reset && previous.size !== header.trails.length;
  for (const t of header.trails) {
    if (!Number.isSafeInteger(t.idx) || t.idx < 0 || seen.has(t.idx) || typeof t.id !== "string" || !t.id ||
        t.offset !== rows || !Number.isSafeInteger(t.count) || t.count < 0 || t.count > 8192)
      throw Error("Invalid Rail window roster");
    seen.add(t.idx);
    rows += t.count;
    const old = previous.get(String(t.idx));
    if (!reset && (old?.id !== t.id || old?.kind !== t.kind)) missing = true;
    if (t.kind === "rail") {
      if (t.count !== stop-append) throw Error("Invalid Rail window tail");
      if (!reset && (old?.grid?.generation !== generation || old?.grid?.capacity !== capacity ||
          old?.grid?.limit !== limit || old?.step !== header.dt || old?.grid?.stop !== append ||
          first < old?.grid?.first || header.t0 <= old?.epoch)) missing = true;
      resident += capacity;
      fixed++;
    } else {
      if (t.kind !== "native" || t.count < 2) throw Error("Invalid moving forecast");
      resident += t.count;
    }
    let last = -Infinity;
    for (let i=0; i<t.count; i++) {
      const offset = (t.offset+i)*ROW;
      const at = data[offset]!;
      if (!(at > last) || (t.kind === "rail" && at !== Math.min(limit,(append+i)*header.dt)))
        throw Error("Invalid Rail window time");
      last = at;
    }
  }
  if (!fixed || rows*ROW !== data.length || resident > 262144)
    throw Error("Invalid Rail window payload");
  for (let i=0; i<data.length; i++) {
    if (!Number.isFinite(data[i])) throw Error("Non-finite Rail state");
  }
  if (missing) return null;
  const next = new Map<string, Track>();
  for (const t of header.trails) {
    const key = String(t.idx);
    if (t.kind !== "rail") {
      next.set(key, {...t, data, width:ROW, adaptive:true});
      continue;
    }
    const track: Track = reset ? {...t, data:new Float64Array(capacity*ROW), width:ROW, adaptive:true} : previous.get(key)!;
    const ring: Float64Array = track.data;
    const tail = data.subarray(t.offset*ROW, (t.offset+t.count)*ROW);
    const pos = (append%capacity)*ROW, split = Math.min(tail.length, ring.length-pos);
    ring.set(tail.subarray(0,split),pos);
    if (split < tail.length) ring.set(tail.subarray(split));
    track.grid = w;
    track.epoch = header.t0;
    track.step = header.dt;
    track.offset = first%capacity;
    track.count = stop-first;
    next.set(key,track);
  }
  return next;
}
