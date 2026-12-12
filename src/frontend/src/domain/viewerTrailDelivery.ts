import type { TrailSegment, WireTrailSegment } from "../types/dashboard";

const keyOf = (segment: TrailSegment) => `${segment.idx}:${segment.part ?? ""}`;
const empty = new Float32Array(0);

/** One ordered port and one segment family. Retain only the last visible geometry. */
export class TrailPatchWriter {
  private previous = new Map<string, Float32Array>();
  private starts = new Map<string, number>();

  encode(segments: TrailSegment[], transfers: ArrayBuffer[]): WireTrailSegment[] {
    const next = new Map<string, Float32Array>();
    const starts = new Map<string, number>();
    const encoded = segments.map(segment => {
      const { points } = segment;
      const key = keyOf(segment);
      const retain = points.length >= 48;
      const previous = retain ? this.previous.get(key) : undefined;
      if (retain && segment.firstVertex != null) starts.set(key,segment.firstVertex);
      let first = 0, end = points.length;
      if (previous) {
        // Compare the representations so signed zero and NaN payloads survive.
        const a = new Uint32Array(previous.buffer, previous.byteOffset, previous.length);
        const b = new Uint32Array(points.buffer, points.byteOffset, points.length);
        const oldStart = this.starts.get(key);
        if (segment.firstVertex != null && oldStart != null && segment.firstVertex >= oldStart) {
          // The first and last points are clipped to the display clock.
          // Verify the retained interior bit-for-bit, including after zoom,
          // reference or camera changes, before sending just two small ends.
          const copyFrom = 3 * (1+segment.firstVertex-oldStart);
          const limit = Math.min(a.length-copyFrom-3,b.length-6);
          let kept = 0;
          while (kept < limit && a[copyFrom+kept] === b[3+kept]) kept++;
          kept -= kept%3;
          if (kept >= 12) {
            const edges = new Float32Array(points.length-kept);
            edges.set(points.subarray(0,3));
            edges.set(points.subarray(kept+3),3);
            transfers.push(edges.buffer);
            next.set(key,points.slice());
            return {...segment,points:edges,patch:{offset:3,length:points.length,copyFrom}};
          }
        }
        const overlap = Math.min(a.length, b.length);
        while (first < overlap && a[first] === b[first]) first++;
        while (end > first && end <= overlap && a[end-1] === b[end-1]) end--;
      }
      const update = end > first ? points.slice(first, end) : empty;
      if (update.length) transfers.push(update.buffer);
      if (retain) {
        if (previous && previous.length === points.length) {
          if (update.length) previous.set(update, first);
          next.set(key, previous);
        } else next.set(key, points.slice());
      }
      const patch = previous && (first > 0 || end < points.length) ? { offset: first, length: points.length } : undefined;
      return patch ? { ...segment, points: update, patch } : { ...segment, points: update };
    });
    this.previous = next;
    this.starts = starts;
    return encoded;
  }
}

export class TrailPatchReader {
  private previous = new Map<string, Float32Array>();

  decode(segments: WireTrailSegment[]): TrailSegment[] {
    const next = new Map<string, Float32Array>();
    const decoded = segments.map(({ patch, ...segment }) => {
      const key = keyOf(segment);
      if (patch) {
        const old = this.previous.get(key);
        const { offset, length, copyFrom } = patch;
        if (copyFrom !== undefined) {
          const kept = length-segment.points.length;
          if (!old || !Number.isSafeInteger(copyFrom) || copyFrom < 0 || copyFrom%3 ||
              !Number.isSafeInteger(length) || length%3 || kept < 0 || copyFrom+kept > old.length ||
              offset !== 3 || segment.points.length < 6 || segment.points.length%3)
            throw new Error("Invalid rolling trail update");
          const points = new Float32Array(length);
          points.set(segment.points.subarray(0,offset));
          points.set(old.subarray(copyFrom,copyFrom+kept),offset);
          points.set(segment.points.subarray(offset),offset+kept);
          segment.points = points;
        } else {
          if (!old || !Number.isSafeInteger(offset) || !Number.isSafeInteger(length) || offset < 0 ||
              length < 0 || length % 3 || offset > old.length || offset + segment.points.length > length ||
              (length > old.length && offset + segment.points.length < length))
            throw new Error("Invalid trail update or missing baseline");
          // Frames can be retained by other views. Never mutate already published vertices.
          if (segment.points.length === 0) segment.points = old.length === length ? old : old.subarray(0, length);
          else {
            const points = new Float32Array(length);
            if (offset) points.set(old.subarray(0, offset));
            points.set(segment.points, offset);
            const end = offset + segment.points.length;
            if (end < length) points.set(old.subarray(end, length), end);
            segment.points = points;
          }
        }
      }
      if (segment.points.length >= 48) next.set(key, segment.points);
      return segment;
    });
    this.previous = next;
    return decoded;
  }
}
