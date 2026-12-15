// One equivalent drive and sequential feed, matching flight_ship.compile_ship.
// Keep geometry independent. This module never infers mass or thrust from meshes.
(() => {
  "use strict";
  const g0=9.80665;
  function defaults() {
    return {
      mass: {
        model:"tanks.v1", dry_mass_kg:4000, dry_com_m:[0,0,0], dry_inertia_kg_m2:[80000,80000,40000],
        tanks:{main:{center_m:[0,0,0],capacity_kg:8000,initial_kg:8000,inertia_per_kg_m2:[2,2,1]}},
      },
      systems:{
        drive:{kind:"main_engine.v1",thrust_n:120000,isp_s:1200,feed_order:["main"]},
        control:{kind:"torque.v1",max_torque_nm:[20000,20000,8000],max_rate_deg_s:[30,30,45],delay_s:0},
      },
    };
  }
  function check(test,message) {
    if (!test) throw new Error(message);
  }
  function number(x,title,zero=false) {
    check(Number.isFinite(x) && (zero ? x>=0 : x>0),title+"须为有限"+(zero ? "非负数。" : "正数。"));
    return x;
  }
  const map=x=>x && typeof x==="object" && !Array.isArray(x);
  const validID=id=>typeof id==="string" && /^[a-z][a-z0-9_-]*$/.test(id);
  function vector(v,title) {
    check(Array.isArray(v) && v.length===3 && v.every(Number.isFinite),title+"需要三个有限数值。");
    return v.slice();
  }
  function inertia(v,title,zero=false) {
    const data=vector(v,title);
    data.forEach(x=>number(x,title,zero));
    const [a,b,c]=[...data].sort((x,y)=>x-y);
    check(c<=a+b,title+"的最大分量不能超过另两项之和。");
    return data;
  }
  function center(v,title,dims) {
    const value=vector(v,title);
    if (dims) {
      const sizes=[dims.width,dims.height,dims.length];
      value.forEach((x,i)=>check(Math.abs(x)<=sizes[i]/2,title+"的 "+"XYZ"[i]+" 坐标超出船体，绝对值上限 "+sizes[i]/2+" m。"));
    }
    return value;
  }
  function normalize(input,dims) {
    const m=input?.mass;
    check(map(m) && map(m.tanks) && map(input.systems),"缺少质量、油箱或系统字段。");
    const single=m.model==="endpoints.v1";
    check(single || m.model==="tanks.v1","不支持的质量模型。");
    const dry=number(m.dry_mass_kg,"空船质量");
    const dryCenter=center(m.dry_com_m,"空船质心",dims);
    const mass={model:"tanks.v1",dry_mass_kg:dry,dry_com_m:dryCenter,
      dry_inertia_kg_m2:inertia(m.dry_inertia_kg_m2,"空船惯量"),tanks:{}};
    const systems={};
    let drive,control;
    for (const [id,sys] of Object.entries(input.systems)) {
      check(validID(id) && map(sys),"无效的系统编号。");
      if (sys.kind==="main_engine.v1" && !drive) {
        check(Array.isArray(sys.feed_order) && sys.feed_order.length,"启用主机时至少需要一个油箱。");
        drive=systems[id]={kind:sys.kind,thrust_n:number(sys.thrust_n,"总推力"),isp_s:number(sys.isp_s,"比冲"),
          feed_order:[...sys.feed_order]};
      } else if (sys.kind==="torque.v1" && !control) {
        control=systems[id]={kind:sys.kind,max_torque_nm:vector(sys.max_torque_nm,"姿控力矩"),
          max_rate_deg_s:vector(sys.max_rate_deg_s,"转速上限"),delay_s:number(sys.delay_s??0,"姿控延迟",true)};
        control.max_torque_nm.forEach(x=>number(x,"姿控力矩"));
        control.max_rate_deg_s.forEach(x=>number(x,"转速上限"));
      } else throw new Error("未知或重复的飞船系统。");
    }
    const keys=Object.keys(m.tanks), order=drive?.feed_order??keys;
    check(order.length===keys.length && new Set(order).size===order.length &&
      order.every(k=>validID(k) && Object.hasOwn(m.tanks,k)),"油箱编号需唯一，以小写字母开头。供油顺序须正好包含每个油箱一次。");
    check(!single || keys.length===1,"端点模型只能有一个油箱。");
    let fuel=0;
    for (const id of [...order].reverse()) {
      const t=m.tanks[id], title="油箱 "+id;
      check(map(t),title+" 数据无效。");
      const capacity=number(t.capacity_kg,title+" 容量"), initial=number(t.initial_kg,title+" 初装",!single);
      check(initial<=capacity,title+" 的初装量超过容量。");
      check(!initial || fuel+initial>fuel,title+" 的初装量低于数值分辨率。");
      fuel+=initial;
      const location=single ? vector(m.initial_com_m,"初装质心").map((x,i)=>x+dry/initial*(x-dryCenter[i])) : t.center_m;
      mass.tanks[id]={center_m:center(location,title+" 中心",dims),capacity_kg:capacity,initial_kg:initial,
        inertia_per_kg_m2:inertia(t.inertia_per_kg_m2,title+" 单位惯量",true)};
    }
    mass.tanks=Object.fromEntries(order.map(k=>[k,mass.tanks[k]]));
    const data={mass,systems};
    for (const fraction of [0,1]) {
      const row=sample(data,fraction);
      check([row.total,row.fuel,row.capacity,...row.center,...row.inertia,row.accel,row.flow,row.dv,row.duration,
        ...(row.angularAcceleration || []),...(row.turn90 || [])]
        .every(x=>x===null || Number.isFinite(x)),"输入导致数值溢出，请缩小参数范围。");
    }
    return data;
  }

  const find=(data,kind)=>Object.entries(data.systems).find(([,sys])=>sys.kind===kind);
  function sample(data,fraction=1) {
    const m=data.mass, dry=m.dry_mass_kg;
    const drive=find(data,"main_engine.v1")?.[1], control=find(data,"torque.v1")?.[1];
    const tanks=(drive?.feed_order??Object.keys(m.tanks)).map(k=>m.tanks[k]).reverse();
    const fuel=tanks.reduce((n,t)=>n+t.initial_kg,0)*fraction;
    const capacity=tanks.reduce((n,t)=>n+t.capacity_kg,0);
    let remaining=fuel, total=dry, center=m.dry_com_m.slice();
    const inertia=m.dry_inertia_kg_m2.slice();
    let xy=0,xz=0,yz=0;
    for (const t of tanks) {
      const amount=Math.min(remaining,t.initial_kg);
      remaining-=amount;
      const d=t.center_m.map((x,i)=>x-center[i]), ratio=amount/(total+amount);
      // Merge inertia about the evolving COM using the parallel axis theorem.
      for (let i=0;i<3;i++) {
        inertia[i]+=amount*t.inertia_per_kg_m2[i]+total*ratio*(d[(i+1)%3]**2+d[(i+2)%3]**2);
        center[i]+=d[i]*ratio;
      }
      xy-=total*ratio*d[0]*d[1];
      xz-=total*ratio*d[0]*d[2];
      yz-=total*ratio*d[1]*d[2];
      total+=amount;
    }
    let turn90=null, angularAcceleration=null;
    if (control) {
      // Same torque ellipsoid and acceleration/cruise/braking phases as flight_core.
      const [xx,yy,zz]=inertia;
      angularAcceleration=[[xx,xy,xz],[xy,yy,yz],[xz,yz,zz]].map(column=>
        1/Math.hypot(...column.map((x,i)=>x/control.max_torque_nm[i])));
      turn90=angularAcceleration.map((alpha,i)=>{
        const rate=control.max_rate_deg_s[i]*Math.PI/180;
        const ramp=Math.min(rate/alpha,Math.sqrt(Math.PI/2/alpha));
        return control.delay_s+ramp+Math.PI/2/(ramp*alpha);
      });
    }
    const ve=drive ? drive.isp_s*g0 : 0;
    const flow=drive && fuel ? drive.thrust_n/ve : 0;
    return {dry,total,fuel,capacity,center,inertia,pitch:turn90?.[0]??null,turn90,angularAcceleration,
      accel:drive ? fuel ? drive.thrust_n/total : 0 : null,
      flow:drive ? flow : null,duration:drive ? fuel ? fuel/flow : 0 : null,
      dv:drive ? ve*Math.log1p(fuel/dry) : null};
  }

  // All calculator inputs use SI, including delta-v in m/s.
  function solve(target,v) {
    const {dry,fuel,dv,isp,thrust,accel,duration,flow}=v;
    const rules={
      dv:()=>g0*isp*Math.log1p(fuel/dry),
      fuel:()=>dry*Math.expm1(dv/(g0*isp)),
      dry:()=>fuel/Math.expm1(dv/(g0*isp)),
      isp:()=>dv/(g0*Math.log1p(fuel/dry)),
      thrust:()=>accel*(dry+fuel),
      accel:()=>thrust/(dry+fuel),
      burnThrust:()=>fuel*g0*isp/duration,
      duration:()=>fuel*g0*isp/thrust,
      flow:()=>thrust/(g0*isp),
      flowThrust:()=>flow*g0*isp,
    };
    check(Object.hasOwn(rules,target),"请选择求解量。");
    for (const [key,x] of Object.entries(v)) number(x,"计算器输入",["dv","fuel"].includes(key));
    const value=rules[target]();
    if (v.fuel===0 && ["thrust","accel","burnThrust"].includes(target))
      throw new Error("初装推进剂为零时不能提供持续推力。");
    check(Number.isFinite(value) && value>=0 && (value>0 || ["dv","fuel","duration"].includes(target)),
      "无有限解，请检查 Δv、推进剂量和比冲。");
    return value;
  }
  function loadFuel(data,amount,expand) {
    number(amount,"推进剂总量",true);
    const tanks=Object.values(data.mass.tanks);
    check(tanks.length,"请先添加油箱。");
    const capacity=tanks.reduce((sum,t)=>sum+t.capacity_kg,0);
    check(expand || amount<=capacity,"所需推进剂超过总容量。勾选同步扩容或修改油箱后重试。");
    for (const t of tanks) {
      t.initial_kg=t.capacity_kg*(amount/capacity);
      if (amount>capacity) t.capacity_kg=t.initial_kg;
      else t.initial_kg=Math.min(t.initial_kg,t.capacity_kg);
    }
  }
  Shipyard.hardware={defaults,normalize,sample,find,solve,loadFuel,validID,g0};
})();
