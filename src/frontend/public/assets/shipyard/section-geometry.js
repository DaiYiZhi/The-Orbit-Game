// Section geometry is computed on the rest mesh, independent of the camera,
// depth buffer, hidden neighbours and exploded-view displacements.
(() => {
  "use strict";
  const J=Shipyard.joints, X=Shipyard.exchange;
  const axes=[[2,1],[0,2],[0,1]];
  const unitAxis=k=>[0,1,2].map(i=>Number(i===k));
  const mid=(a,b)=>a.map((x,i)=>(x+b[i])*.5);
  const project=(p,k)=>axes[k].map(i=>p[i]);
  function lift(p,k,at) {
    const world=[0,0,0];
    world[k]=at;
    axes[k].forEach((i,j)=>world[i]=p[j]);
    return world;
  }
  function section(batches,k,at) {
    const [u,v]=axes[k], segments=[];
    const coplanar=new Map();
    const edgeKey=p=>p.join(",");
    // Treat a coplanar face as an outline. Cancel shared triangulation edges.
    function boundary(a,b) {
      const p=edgeKey(a), q=edgeKey(b), key=p<q ? p+"/"+q : q+"/"+p;
      if (coplanar.has(key)) coplanar.delete(key);
      else coplanar.set(key,[a,b]);
    }
    for (const {vertices:t} of batches) {
      for (let n=0;n<t.length;n+=18) {
        const a=t[n+k], b=t[n+6+k], c=t[n+12+k];
        if (at<Math.min(a,b,c) || at>Math.max(a,b,c)) continue;
        const pt=i=>[t[n+i+u],t[n+i+v]];
        if (a===at && b===at && c===at) {
          boundary(pt(0),pt(6)); boundary(pt(6),pt(12)); boundary(pt(12),pt(0));
          continue;
        }
        const pair=[];
        for (let i=0;i<18;i+=6) {
          const j=(i+6)%18, d=t[n+i+k]-at, e=t[n+j+k]-at;
          if (d===0) pair.push(pt(i));
          else if ((d<0 && e>0) || (d>0 && e<0)) {
            const f=d/(d-e);
            pair.push([u,v].map(r=>t[n+i+r]+(t[n+j+r]-t[n+i+r])*f));
          }
        }
        if (pair.length===2) segments.push(pair);
      }
    }
    for (const pair of coplanar.values()) segments.push(pair);
    return segments;
  }
  function intersection([a,b],[c,d]) {
    const [x,y]=J.sub(b,a), [u,v]=J.sub(d,c), [i,j]=J.sub(c,a);
    const det=x*v-y*u;
    if (Math.abs(det)<=1e-10*Math.hypot(x,y)*Math.hypot(u,v)) return null;
    const f=(i*v-j*u)/det;
    return [a[0]+x*f,a[1]+y*f];
  }
  function nearest(p,[a,b],line=false) {
    const [x,y]=J.sub(b,a), len=x*x+y*y;
    if (!len) return a;
    const t=((p[0]-a[0])*x+(p[1]-a[1])*y)/len;
    const f=line ? t : Math.min(1,Math.max(0,t));
    return [a[0]+x*f,a[1]+y*f];
  }
  function landmarks(segments,guides,center) {
    const points=[];
    for (let i=0;i<guides.length;i++) {
      const [a,b]=guides[i];
      points.push([a,"参考端点"],[b,"参考端点"],[mid(a,b),"参考中点"]);
      for (let j=0;j<i;j++) {
        const p=intersection(guides[i],guides[j]);
        if (p) points.push([p,"参考交点"]);
      }
    }
    if (segments.length) {
      const low=[Infinity,Infinity], high=[-Infinity,-Infinity];
      for (const pair of segments) for (const point of pair) for (const i of [0,1]) {
        low[i]=Math.min(low[i],point[i]);
        high[i]=Math.max(high[i],point[i]);
      }
      points.push([mid(low,high),"截面中心"]);
    }
    points.push([center,"外廓中心"]);
    return points;
  }
  function snap(raw,tolerance,points,segments,guides) {
    let distance=tolerance, result=null;
    function offer(p,label) {
      const d=Math.hypot(raw[0]-p[0],raw[1]-p[1]);
      if (d<distance) { distance=d; result={point:p,label}; }
    }
    // At a crossing through a midpoint, report the intersection consistently.
    for (const [p,name] of points) if (name==="参考交点") offer(p,name);
    if (result && distance<=tolerance*.5) return result;
    for (const [p,name] of points) offer(p,name);
    if (result) return result;
    for (const [a,b] of segments) {
      offer(a,"轮廓端点"); offer(b,"轮廓端点"); offer(mid(a,b),"轮廓中点");
    }
    if (result) return result;
    for (const line of guides) offer(nearest(raw,line,true),"参考线");
    for (const segment of segments) offer(nearest(raw,segment),"截面边");
    return result || {point:raw,label:"自由"};
  }

  const worldPoint=(row,v)=>X.point(row.matrix,...v);
  const localPoint=(row,v)=>J.local(row.matrix,v);
  const toWorld=(row,v)=>J.unit(J.direction(row.matrix,v));
  const toLocal=(row,v)=>J.unit(J.local(row.matrix,v,true));
  const length=v=>Math.hypot(...v);
  // Map offsets about each part's own bounds centre. Reflection reverses
  // handedness: transform a rotation axis as an axial vector, not a point.
  function symmetry(from,to,origin,mode,total) {
    const a=J.sub(from.bounds.center,origin), b=J.sub(to.bounds.center,origin);
    const tolerance=Math.max(1e-6,Math.max(length(a),length(b))*.003);
    const mirror=k=>v=>v.map((x,i)=>i===k ? -x : x);
    function ring(k) {
      const i=(k+1)%3, j=(k+2)%3, r=Math.hypot(a[i],a[j]), s=Math.hypot(b[i],b[j]);
      if (Math.min(r,s)<tolerance) return null;
      const angle=Math.atan2(b[j],b[i])-Math.atan2(a[j],a[i]);
      const c=Math.cos(angle), d=Math.sin(angle);
      return v=>{
        const out=v.slice();
        out[i]=v[i]*c-v[j]*d; out[j]=v[i]*d+v[j]*c;
        return out;
      };
    }
    if (from===to || mode==="shared") return {mode:"shared",point:p=>p.slice(),axis:v=>v.slice()};
    if (mode==="auto") {
      const reflected=[0,1,2].find(k=>Math.abs(a[k])>tolerance && length(J.sub(mirror(k)(a),b))<tolerance);
      const radial=ring(2);
      if (total>2 && radial && length(J.sub(radial(a),b))<tolerance) mode="ring2";
      else if (reflected!==undefined) mode="mirror"+reflected;
      else if (from.obj.definition===to.obj.definition && from.part.source===to.part.source) mode="local";
      else mode="parallel";
    }
    let map=v=>v, sign=1;
    if (mode.startsWith("mirror")) {
      map=mirror(Number(mode.at(-1)));
      sign=-1;
    } else if (mode.startsWith("ring")) {
      const rotate=ring(Number(mode.at(-1)));
      if (rotate) map=rotate;
      else mode="parallel";
    } else if (mode==="local") {
      map=v=>J.direction(to.matrix,J.local(from.matrix,v,true));
      const det=row=>{
        const m=row.matrix;
        const cross=Shipyard.cross(m.slice(0,3),m.slice(4,7));
        return Math.sign(cross.reduce((s,x,i)=>s+x*m[i+8],0));
      };
      sign=det(from)*det(to);
    }
    return {mode,point:p=>J.add(to.bounds.center,map(J.sub(p,from.bounds.center))),
      axis:v=>J.unit(map(v).map(x=>sign*x))};
  }
  function assign(from,to,origin,mode,total,draft) {
    const match=symmetry(from,to,origin,mode,total);
    const local=p=>localPoint(to,match.point(p));
    const joint=J.read({parent:to.joint?.parent || "",pivot:local(draft.pivot),
      axis:toLocal(to,match.axis(draft.axis)),enabled:draft.enabled,minDeg:draft.minDeg,maxDeg:draft.maxDeg,restDeg:draft.restDeg,
      sweep:to.joint?.sweep??0,period:to.joint?.period??6,
      guides:draft.guides.map(pair=>pair.map(local))});
    return {joint,mode:match.mode};
  }
  Shipyard.sectionMath={axes,unitAxis,mid,project,lift,section,intersection,nearest,landmarks,snap,
    worldPoint,localPoint,toWorld,toLocal,symmetry,assign};
})();
