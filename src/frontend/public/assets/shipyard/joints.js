// Revolute mates in rest-pose coordinates. Their transforms are visual only.
(() => {
  "use strict";
  const sub=(a,b)=>a.map((v,i)=>v-b[i]);
  const add=(a,b)=>a.map((v,i)=>v+b[i]);
  const dot=(a,b)=>a.reduce((sum,x,i)=>sum+x*b[i],0);
  const vec=v=>Array.isArray(v) && v.length===3 && v.every(Number.isFinite);
  function unit(v) {
    const d=vec(v) && Math.hypot(...v);
    if (!d || !Number.isFinite(d)) throw new Error("接头转轴需要非零方向。");
    return v.map(n=>n/d);
  }
  function settings(s={}) {
    const {sweep=55,period=6}=s;
    if (!Number.isFinite(sweep) || sweep<0 || sweep>180 || !Number.isFinite(period) || period<.25 || period>600)
      throw new Error("接头半幅为 0 至 180°，一个往返周期为 0.25 至 600 秒。");
    const result={sweep,period};
    if (s.minDeg!==undefined || s.maxDeg!==undefined || s.restDeg!==undefined || s.enabled!==undefined) {
      const {minDeg=-180,maxDeg=180,restDeg=0,enabled=true}=s;
      const angle=v=>Number.isFinite(v) && Math.abs(v)<=360;
      if (![minDeg,maxDeg].every(v=>v===null || angle(v)) || !angle(restDeg) || typeof enabled!=="boolean")
        throw new Error("请填写 −360° 至 360° 的有效角度。");
      if (minDeg!==null && maxDeg!==null && (maxDeg<minDeg || maxDeg-minDeg>360))
        throw new Error("最小角不能大于最大角，行程最多为 360°。");
      if (restDeg<(minDeg??-Infinity) || restDeg>(maxDeg??Infinity))
        throw new Error("静止角必须在启用的限位之间。");
      Object.assign(result,{minDeg,maxDeg,restDeg,enabled});
    }
    return result;
  }
  const rest=j=>j.restDeg??0;
  function limit(j,value) {
    const {minDeg=-180,maxDeg=180}=j;
    return j.enabled===false ? rest(j) : Math.max(minDeg??-Infinity,Math.min(maxDeg??Infinity,value));
  }
  // Open stops remain unbounded in the file. Show one revolution around the
  // rest pose, extending to the active stop for one-sided travel.
  function range(j) {
    const {minDeg=-180,maxDeg=180}=j;
    const lo=minDeg??Math.max(-360,Math.min(rest(j)-180,maxDeg===null ? Infinity : maxDeg-360));
    const hi=maxDeg??Math.min(360,Math.max(rest(j)+180,minDeg===null ? -Infinity : minDeg+360));
    return [lo,hi];
  }
  function describe(j) {
    const {minDeg=-180,maxDeg=180}=j;
    const span=minDeg===null && maxDeg===null ? "自由旋转" :
      (minDeg===null ? "无下限" : minDeg+"°")+" 至 "+(maxDeg===null ? "无上限" : maxDeg+"°");
    return j.enabled===false ? "固定于 "+rest(j)+"°" : span+" · 静止 "+rest(j)+"°";
  }
  const canPlay=j=>j.enabled!==false && j.sweep>0 && (j.minDeg==null || j.minDeg!==j.maxDeg);

  // A body-space definition for readers that do not have the editor project
  // or a GLB decoder. Local geometry and guide lines stay in the drawing.
  const namespace="orbit.rotation_constraints";
  function catalog(joints,parts) {
    const entries=Object.create(null);
    for (const j of joints) {
      const part=parts.get(j.id);
      const {minDeg=-180,maxDeg=180,restDeg=0,enabled=true}=settings(j);
      entries[j.id]={component_id:part?.group || j.id,base_id:part?.joint?.parent || j.parent || null,
        pivot_m:j.pivot,axis:j.axis,enabled,min_deg:minDeg,max_deg:maxDeg,rest_deg:restDeg};
    }
    return {version:1,frame:"body",joints:entries};
  }
  function fromCatalog(record) {
    if (!record || !["min_deg","max_deg","rest_deg","enabled"].every(key=>Object.hasOwn(record,key)))
      throw new Error("旋转约束字段不完整。");
    const {minDeg,maxDeg,restDeg,enabled}=settings({minDeg:record.min_deg,maxDeg:record.max_deg,
      restDeg:record.rest_deg,enabled:record.enabled});
    return {minDeg,maxDeg,restDeg,enabled};
  }
  function read(s) {
    if (!s || !(s.parent==="" || (typeof s.parent==="string" && /^[a-z][a-z0-9_-]{0,62}$/.test(s.parent))) ||
      !vec(s.pivot) || !vec(s.axis) || Math.hypot(...s.axis)<1e-12) throw new Error("无效的装配接头。");
    const out={parent:s.parent,pivot:s.pivot.slice(),axis:s.axis.slice(),...settings(s)};
    if (s.guides!==undefined) {
      if (!Array.isArray(s.guides) || s.guides.length>64 || !s.guides.every(line=>
        Array.isArray(line) && line.length===2 && line.every(p=>vec(p) && p.every(v=>Math.abs(v)<=1e8))
        && Math.hypot(...sub(...line))>1e-12)) throw new Error("接头参考线无效。");
      out.guides=s.guides.map(line=>line.map(p=>p.slice()));
    }
    return out;
  }
  function direction(matrix,v) {
    return [0,1,2].map(i=>matrix[i]*v[0]+matrix[i+4]*v[1]+matrix[i+8]*v[2]);
  }
  function local(m,world,vector=false) {
    const [x,y,z]=[0,4,8].map(i=>m.slice(i,i+3));
    const {cross}=Shipyard, det=dot(x,cross(y,z));
    const v=vector ? world : sub(world,m.slice(12,15));
    if (!det) throw new Error("无法反算装配坐标。");
    return [cross(y,z),cross(z,x),cross(x,y)].map(axis=>dot(axis,v)/det);
  }
  function hierarchy(items,rows) {
    const lookup=new Map(items.map(p=>[p.key,p])), ordered=[], state=new Map();
    function visit(item,depth=0) {
      if (!item?.joint || state.get(item)===2) return;
      if (depth>64 || state.get(item)===1) throw new Error("接头不能形成循环，最多嵌套 64 层。");
      state.set(item,1);
      const joint=read(item.joint);
      const parent=lookup.get(joint.parent);
      if (joint.parent && !parent) throw new Error("找不到接头基座，请先解除关联或重新指定。");
      visit(parent,depth+1);
      const {matrix}=rows.get(item);
      const pivot=add(direction(matrix,joint.pivot),matrix.slice(12,15));
      if (pivot.some(x=>Math.abs(x)>1e8)) throw new Error("接头原点超出范围。");
      ordered.push({id:item.key,parent:parent?.joint ? parent.key : "",pivot,
        axis:unit(direction(matrix,joint.axis)),...settings(joint)});
      state.set(item,2);
    }
    for (const p of items) visit(p);
    return ordered;
  }
  function offset(joints,center) {
    return joints.map(j=>({...j,pivot:sub(j.pivot,center)}));
  }
  function transforms(joints,seconds,manual) {
    const transforms=new Map();
    for (const j of joints) {
      const degrees=manual ? (manual.id===j.id || manual.ids?.has(j.id) ? manual.angle : rest(j))
        : rest(j)+j.sweep*Math.sin(seconds*2*Math.PI/j.period);
      const angle=limit(j,degrees)*Math.PI/180;
      const [x,y,z]=j.axis, c=Math.cos(angle), s=Math.sin(angle), d=1-c;
      const m=[c+x*x*d,y*x*d+z*s,z*x*d-y*s,0, x*y*d-z*s,c+y*y*d,z*y*d+x*s,0,
        x*z*d+y*s,y*z*d-x*s,c+z*z*d,0, 0,0,0,1];
      const shift=sub(j.pivot,direction(m,j.pivot));
      for (let i=0;i<3;i++) m[12+i]=shift[i];
      transforms.set(j.id,j.parent ? Shipyard.exchange.mul(transforms.get(j.parent),m) : m);
    }
    return transforms;
  }
  // Avoid re-tessellating or allocating an entire model during playback.
  function move(batch,m) {
    const v=batch.vertices, out=batch.animated ??= new Float32Array(v.length);
    for (let i=0;i<v.length;i+=6) {
      for (let k=0;k<3;k++) {
        out[i+k]=v[i]*m[k]+v[i+1]*m[4+k]+v[i+2]*m[8+k]+m[12+k];
        out[i+k+3]=v[i+3]*m[k]+v[i+4]*m[4+k]+v[i+5]*m[8+k];
      }
    }
    return out;
  }
  // The highest point may belong to a protrusion elsewhere on the model.
  function top(row) {
    const [x,,z]=row.bounds.center;
    let y=-Infinity;
    for (const {vertices:v} of row.batches) {
      for (let i=0;i<v.length;i+=18) {
        const bx=v[i+6]-v[i], bz=v[i+8]-v[i+2], cx=v[i+12]-v[i], cz=v[i+14]-v[i+2];
        const det=bx*cz-bz*cx;
        if (!det) continue;
        const a=((x-v[i])*cz-(z-v[i+2])*cx)/det, b=(bx*(z-v[i+2])-bz*(x-v[i]))/det;
        if (a>=-1e-6 && b>=-1e-6 && a+b<=1.000001)
          y=Math.max(y,v[i+1]*(1-a-b)+v[i+7]*a+v[i+13]*b);
      }
    }
    return [x,Number.isFinite(y) ? y : row.bounds.high[1],z];
  }
  Shipyard.joints={settings,limit,rest,range,describe,canPlay,namespace,catalog,fromCatalog,
    read,hierarchy,offset,transforms,move,unit,local,sub,add,top,direction};
})();
