(() => {
  "use strict";
  const S=Shipyard.sectionMath, J=Shipyard.joints;
  const $=id=>document.getElementById("ax-"+id);
  const modal=document.getElementById("axis-editor"), canvas=$("canvas"), ctx=canvas.getContext("2d");
  const previewCanvas=document.getElementById("axis-preview");
  const preview=Shipyard.viewport(previewCanvas,()=>{},()=>{});
  const format=v=>Number(v.toPrecision(7)).toString();
  const label={auto:"智能对称",local:"局部",shared:"共轴",parallel:"同向",limits:"保留各自轴心",
    mirror0:"镜像 X",mirror1:"镜像 Y",mirror2:"镜像 Z",ring0:"环形 X",ring1:"环形 Y",ring2:"环形 Z"};
  const fields={};
  for (const name of ["pivot","vector"]) {
    fields[name]=[..."XYZ"].map(letter=>{
      const field=document.createElement("input"), wrap=document.createElement("label");
      Object.assign(field,{type:"number",step:"any",required:true});
      field.ariaLabel=(name==="pivot" ? "装配轴心 " : "装配轴向 ")+letter;
      wrap.textContent=letter;
      wrap.append(field);
      $(name).append(wrap);
      return field;
    });
  }
  const set=(name,v)=>fields[name].forEach((el,i)=>el.value=v[i]);
  const get=name=>fields[name].map(el=>el.valueAsNumber);
  const clamp=(x,a,b)=>Math.min(b,Math.max(a,x));
  const drawDial=Shipyard.rotationDial($("dial"),$("span"),(key,value)=>{
    $(key).value=value;
    if (key==="drive") drive();
    else update(value);
  });
  function constraints() {
    const minDeg=$("low-on").checked ? $("low").valueAsNumber : null;
    const maxDeg=$("high-on").checked ? $("high").valueAsNumber : null;
    const restDeg=$("rest").valueAsNumber;
    const enabled=$("on").checked;
    J.settings({minDeg,maxDeg,restDeg,enabled});
    return {minDeg,maxDeg,restDeg,enabled};
  }
  function loadConstraints(j) {
    const {enabled=true,minDeg=-180,maxDeg=180,restDeg=0}=j??{minDeg:-45,maxDeg:45};
    $("on").checked=enabled;
    $("low-on").checked=minDeg!==null;
    $("high-on").checked=maxDeg!==null;
    $("low").value=minDeg??Math.max(-360,restDeg-90);
    $("high").value=maxDeg??Math.min(360,restDeg+90);
    $("rest").value=restDeg;
    $("drive").min=-360;
    $("drive").max=360;
    $("drive").value=restDeg;
  }
  let state;
  function message(text,error=false) {
    $("message").textContent=text;
    $("message").classList.toggle("error",error);
  }
  function inspect(requested) {
    const {base,targets,origin,guides}=state;
    const pivot=get("pivot"), axis=$("mode").value==="limits" ? null : J.unit(get("vector"));
    const limits=constraints();
    const [minDeg,maxDeg]=J.range(limits);
    if (axis && pivot.some(n=>!Number.isFinite(n) || Math.abs(n)>1e8)) throw new Error("请填写有效轴心坐标。");
    const {enabled,restDeg}=limits, mode=$("mode").value;
    const list=mode==="one" ? [base] : targets;
    const changes=new Map(), summary=new Map();
    for (const row of list) {
      const mapped=mode==="limits" ?
        {mode,joint:J.read({...row.joint,...limits})} :
        S.assign(base,row,origin,mode,list.length,{pivot,axis,guides,...limits});
      changes.set(row.part.key,mapped.joint);
      if (base!==row) summary.set(mapped.mode,(summary.get(mapped.mode)||0)+1);
    }
    $("mapping").textContent=summary.size ? "基准件 1 件 · "+[...summary].map(([key,n])=>label[key]+" "+n+" 件").join(" · ") : "只设置当前基准件。";
    $("save").textContent="应用到 "+changes.size+" 件";
    const slider=$("drive");
    const value=clamp(Number.isFinite(requested) ? requested : slider.valueAsNumber,minDeg,maxDeg);
    Object.assign(slider,{min:minDeg,max:maxDeg,disabled:!enabled || minDeg===maxDeg,value:enabled ? value : restDeg});
    $("minimum").disabled=!enabled || limits.minDeg===null;
    $("maximum").disabled=!enabled || limits.maxDeg===null;
    state.limits=limits;
    state.changes=changes;
    message(J.describe(limits)+"　·　建模零点 0°");
  }
  function update(requested) {
    const keep=$("mode").value==="limits";
    $("axis-data").hidden=keep;
    $("guides").hidden=keep;
    $("edit").disabled=keep;
    $("low").disabled=!$("low-on").checked;
    $("high").disabled=!$("high-on").checked;
    try {
      inspect(requested);
      $("save").disabled=false;
      $("test").disabled=false;
      if (state.testing) showPose();
    } catch (e) {
      state.changes=null;
      $("save").disabled=true;
      $("test").disabled=true;
      $("drive").disabled=true;
      $("minimum").disabled=$("maximum").disabled=true;
      message(e.message,true);
    }
    $("dial-box").hidden=!state.testing || !state.changes;
    for (const b of modal.querySelectorAll("[data-capture]")) b.disabled=!state.testing || !state.changes;
    paint();
  }
  function drive() {
    const slider=$("drive"), angle=slider.valueAsNumber;
    $("deg").textContent=Number(angle.toFixed(2))+"°";
    slider.style.setProperty("--amount",100*(angle-Number(slider.min))/(Number(slider.max)-Number(slider.min)||1)+"%");
    if (state.changes) {
      preview.drive(state.base.part.key,angle,new Set(state.changes.keys()));
      drawDial(state.limits,angle);
    }
  }
  function showPose() {
    if (!state.changes) return;
    const mesh=state.previewMesh ??= state.model();
    const posed=state.rows.map(row=>({key:row.part.key,joint:state.changes.get(row.part.key) ?? row.joint}));
    const byPart=new Map(posed.map((obj,i)=>[obj,state.rows[i]]));
    mesh.joints=J.offset(J.hierarchy(posed,byPart),mesh.center);
    preview.update(mesh,state.targets.filter(t=>state.changes.has(t.part.key)).map(t=>t.part));
    drive();
  }
  function tab(testing) {
    state.testing=testing;
    $("edit").ariaPressed=String(!testing);
    $("test").ariaPressed=String(testing);
    $("tools").hidden=$("slice").hidden=canvas.hidden=testing;
    previewCanvas.hidden=$("drive-panel").hidden=!testing;
    $("location").hidden=testing;
    $("dial-box").hidden=!testing || !state.changes;
    for (const b of modal.querySelectorAll("[data-capture]")) b.disabled=!testing || !state.changes;
    state.cursor=null;
    state.first=null;
    if (testing) {
      $("hint").textContent="拖动蓝点和橙点设限位，绿点设静止角 · 拖动圆环试转";
      showPose();
    } else {
      setTool(state.tool);
      paint();
    }
  }
  function setTool(tool) {
    state.tool=tool;
    state.first=null;
    state.cursor=null;
    for (const el of modal.querySelectorAll("[data-ax-tool]")) el.ariaPressed=String(el.dataset.axTool===tool);
    $("hint").textContent={
      point:"在剖面内点选轴心 · 按住 Alt 暂停吸附",
      guide:"在同一剖面点两次画参考线 · Shift 锁水平或垂直",
      axis:"依次点选轴心和方向点 · 第二点可取自另一深度",
    }[tool];
    paint();
  }

  function reference() {
    const row=state.base=state.targets[+$("reference").value], joint=row.joint;
    const axis=joint ? S.toWorld(row,joint.axis) : S.unitAxis(state.start?.axis??1);
    const pivot=joint ? S.worldPoint(row,joint.pivot) : row.bounds.center;
    state.guides=(joint?.guides || []).map(pair=>pair.map(p=>S.worldPoint(row,p)));
    set("pivot",pivot); set("vector",axis);
    loadConstraints(joint);
    $("part").textContent=row.name;
    const k=state.start?.axis??axis.map(Math.abs).indexOf(Math.max(...axis.map(Math.abs)));
    const initial=state.start?.at??pivot[k];
    const at=initial<row.bounds.low[k] || initial>row.bounds.high[k] ? row.bounds.center[k] : initial;
    state.start=null;
    state.tool="point";
    state.first=null;
    state.cursor=null;
    state.testing=false;
    slice(k,at,true);
    guidesList();
    tab(false);
    update();
  }
  function slice(k,at,fit=false) {
    const row=state.base;
    const lo=row.bounds.low[k], hi=row.bounds.high[k];
    state.at=clamp(at,lo,hi);
    state.k=k;
    if (state.tool!=="axis") state.first=null;
    state.cursor=null;
    if (fit) { state.zoom=1; state.pan=[0,0]; }
    const t=hi>lo ? (state.at-lo)/(hi-lo) : .5;
    $("depth").value=t*1000;
    $("depth").style.setProperty("--amount",t*100+"%");
    $("depth").disabled=lo===hi;
    $("offset").value=format(state.at);
    for (const btn of modal.querySelectorAll("[data-ax-plane]")) btn.ariaPressed=String(+btn.dataset.axPlane===k);
    state.segments=S.section(row.batches,k,state.at);
    refreshGuides();
  }
  function refreshGuides() {
    const {k,at,base,segments,guides}=state;
    const tolerance=Math.max(1e-8,base.bounds.size[k]*1e-6);
    state.lines=guides.filter(pair=>pair.every(p=>Math.abs(p[k]-at)<=tolerance))
      .map(pair=>pair.map(p=>S.project(p,k)));
    state.points=S.landmarks(segments,state.lines,S.project(base.bounds.center,k));
    paint();
  }
  function guidesList() {
    const target=$("guides");
    target.replaceChildren();
    const header=document.createElement("strong");
    header.textContent="参考线 · "+state.guides.length;
    target.append(header);
    function button(row,text,fn) {
      const b=document.createElement("button");
      b.textContent=text;
      b.onclick=fn;
      row.append(b);
    }
    if (!state.guides.length) {
      const text=document.createElement("p");
      text.textContent="画两条参考线可吸附交点。单条线可取中点，或直接作为转轴。";
      target.append(text);
    }
    state.guides.forEach(([a,b],i)=>{
      const row=document.createElement("div"), tag=document.createElement("span");
      row.className="ax-row";
      tag.textContent="L"+(i+1);
      tag.title=format(Math.hypot(...J.sub(a,b)))+" m";
      row.append(tag);
      const plane=[0,1,2].filter(k=>Math.abs(a[k]-b[k])<=Math.max(1e-8,state.base.bounds.size[k]*1e-6));
      if (plane.length) button(row,"定位",()=>{
        const k=plane.includes(state.k) ? state.k : plane[0];
        tab(false);
        slice(k,(a[k]+b[k])/2,true);
      });
      button(row,"取中点",()=>{set("pivot",S.mid(a,b)); update();});
      button(row,"用作轴",()=>{set("pivot",S.mid(a,b));set("vector",J.unit(J.sub(b,a)));update();});
      button(row,"删除",()=>{state.guides.splice(i,1);guidesList();});
      target.append(row);
    });
    $("back").disabled=$("clear").disabled=!state.guides.length;
    refreshGuides();
    update();
  }

  function paint() {
    if (!state || state.testing || !modal.open || !canvas.clientWidth) return;
    const {k,at,base,segments,pan,zoom}=state;
    const width=canvas.clientWidth,height=canvas.clientHeight,ratio=Math.min(2,window.devicePixelRatio || 1);
    if (canvas.width!==Math.round(width*ratio) || canvas.height!==Math.round(height*ratio)) {
      canvas.width=Math.round(width*ratio);canvas.height=Math.round(height*ratio);
    }
    ctx.setTransform(ratio,0,0,ratio,0,0);
    ctx.clearRect(0,0,width,height);
    const [u,v]=S.axes[k], size=base.bounds.size;
    const scale=zoom*Math.min(width*.78/(size[u]||1e-6),height*.68/(size[v]||1e-6));
    const [cu,cv]=S.project(base.bounds.center,k);
    const cx=width/2+pan[0], cy=height/2+pan[1];
    const screen=([x,y])=>[cx+(x-cu)*scale,cy-(y-cv)*scale];
    state.plane=([x,y])=>[cu+(x-cx)/scale,cv-(y-cy)/scale];
    state.scale=scale;
    function line(a,b,color,weight=1) {
      ctx.beginPath();ctx.strokeStyle=color;ctx.lineWidth=weight;
      ctx.moveTo(...a);ctx.lineTo(...b);ctx.stroke();
    }
    function dot(a,r,color,fill=true) {
      ctx.beginPath(); ctx.arc(...a,r,0,Math.PI*2); ctx.lineWidth=1.5;
      if (fill) {ctx.fillStyle=color;ctx.fill();} else {ctx.strokeStyle=color;ctx.stroke();}
    }
    function text(s,x,y,color) {
      ctx.fillStyle=color;ctx.font="12px Consolas, monospace";ctx.fillText(s,x,y);
    }
    const pitch=10**Math.floor(Math.log10(100/scale));
    for (const axis of [0,1]) {
      const [lo,hi]=[state.plane([0,height])[axis],state.plane([width,0])[axis]];
      const start=Math.ceil(lo/pitch);
      for (let i=0;i<200 && (start+i)*pitch<=hi;i++) {
        const value=(start+i)*pitch;
        const [x,y]=screen([value,value]);
        const major=(start+i)%5===0;
        line(axis?[0,y]:[x,0],axis?[width,y]:[x,height],major?"#2c4052":"#203040");
        if (major) text(format(value),axis?6:x+3,axis?y-3:height-6,"#778e9e");
      }
    }
    ctx.setLineDash([5,5]);
    line([cx,0],[cx,height],"#61768c"); line([0,cy],[width,cy],"#61768c");
    ctx.setLineDash([]);
    ctx.strokeStyle="#cadfeb";ctx.lineWidth=1.6;ctx.beginPath();
    for (const [a,b] of segments) {ctx.moveTo(...screen(a));ctx.lineTo(...screen(b));}
    ctx.stroke();
    if (!segments.length) text("当前剖面无轮廓，请移动切面",14,66,"#ffb381");
    for (const [a,b] of state.lines) {
      const p=screen(a), q=screen(b), dist=Math.hypot(...J.sub(q,p));
      if (dist<1e-6) continue;
      const delta=J.sub(q,p).map(x=>x*(width+height)/dist);
      ctx.setLineDash([6,5]);line(J.sub(p,delta),J.add(q,delta),"#cf965c");ctx.setLineDash([]);
      line(p,q,"#ffb571",1.7);
      for (const pos of [p,q,S.mid(p,q)]) dot(pos,3,"#ffb571");
    }
    for (const [p,label] of state.points) {
      if (label==="参考交点") dot(screen(p),4,"#ffdd97",false);
      if (label==="截面中心") dot(screen(p),5,"#c2e4ff",false);
    }
    const pivot=get("pivot"), axis=get("vector");
    if (pivot.every(Number.isFinite) && axis.every(Number.isFinite) && Math.hypot(...axis)>0) {
      const anchor=screen(S.project(pivot,k)), delta=J.unit(axis);
      const tail=[delta[u]*66,-delta[v]*66],tip=J.add(anchor,tail);
      line(J.sub(anchor,tail),tip,"#72efc4",2);
      dot(anchor,9,"#72efc4",false);dot(anchor,3,"#72efc4");
      if (Math.hypot(...tail)>8) dot(tip,4,"#72efc4");
      const offset=pivot[k]-at;
      text("轴心"+(Math.abs(offset)>1e-7 ? " · 距剖面 "+format(offset)+" m" : ""),anchor[0]+14,anchor[1]-12,"#8bf0ce");
    }
    const cursor=state.cursor;
    if (state.first) {
      const p=screen(S.project(state.first,k));
      dot(p,4,"#ff914e");
      if (cursor) line(p,screen(cursor.point),"#ffb381",1.5);
    }
    if (cursor) dot(screen(cursor.point),6,"#ffdb91",false);
    const pos=cursor?.point || [cu,cv];
    $("location").textContent=(cursor?.label || "剖面")+"　"+"XYZ"[u]+" "+format(pos[0])+"　"+"XYZ"[v]+" "+format(pos[1])+
      "　"+"XYZ"[k]+" "+format(at)+" m";
    text("+"+"XYZ"[u]+" →",width-66,height-24,"#a1c8da");
    text("+"+"XYZ"[v]+" ↑",width-66,height-43,"#a1c8da");
  }
  function cursor(e) {
    const raw=state.plane([e.offsetX,e.offsetY]);
    const hit=$("snap").checked && !e.altKey ?
      S.snap(raw,9/state.scale,state.points,state.segments,state.lines) : {point:raw,label:"自由"};
    if (state.first && e.shiftKey) {
      const a=S.project(state.first,state.k), [x,y]=J.sub(hit.point,a);
      const i=Math.abs(x)>Math.abs(y) ? 1 : 0;
      hit.point=hit.point.slice();
      hit.point[i]=a[i];
      hit.label=i ? "水平" : "垂直";
    }
    return hit;
  }
  canvas.oncontextmenu=e=>e.preventDefault();
  canvas.onpointerdown=e=>{
    if (!state.plane) return;
    if (e.button!==0 || e.ctrlKey) {
      canvas.setPointerCapture(e.pointerId);
      state.drag={x:e.clientX,y:e.clientY,pan:state.pan};
      return;
    }
    state.cursor=cursor(e);
    const p=S.lift(state.cursor.point,state.k,state.at);
    if (state.tool==="point") {
      set("pivot",p);
    } else if (!state.first) {
      state.first=p;
      $("hint").textContent=state.tool==="axis" ? "点第二点确定正方向，可移动剖面 · Esc 取消第一点" :
        "点选参考线另一端 · Shift 锁方向，Esc 取消第一点";
    } else {
      const vector=J.sub(p,state.first);
      if (Math.hypot(...vector)<1e-10) return message("两点不能重合，请另选一点。",true);
      if (state.tool==="axis") {
        set("pivot",state.first); set("vector",J.unit(vector)); setTool("point");
      } else {
        if (state.guides.length>=64) return message("最多保留 64 条参考线。",true);
        state.guides.push([state.first,p]);setTool("guide");guidesList();
      }
    }
    update();
  };
  canvas.onlostpointercapture=()=>{if (state) state.drag=null;};
  canvas.onpointermove=e=>{
    if (!state?.plane) return;
    const d=state.drag;
    if (d) state.pan=[d.pan[0]+e.clientX-d.x,d.pan[1]+e.clientY-d.y];
    else state.cursor=cursor(e);
    paint();
  };
  canvas.onpointerleave=()=>{if (state) {state.cursor=null;paint();}};
  canvas.onwheel=e=>{
    e.preventDefault();
    const z=clamp(state.zoom*Math.exp(-e.deltaY*.0015),.1,60);
    const v=[e.offsetX-canvas.clientWidth/2,e.offsetY-canvas.clientHeight/2];
    state.pan=v.map((x,i)=>x-(x-state.pan[i])*z/state.zoom);
    state.zoom=z;
    paint();
  };
  new ResizeObserver(paint).observe(canvas);
  $("depth").oninput=()=>{
    const {base,k}=state;
    slice(k,base.bounds.low[k]+$("depth").valueAsNumber/1000*base.bounds.size[k]);
  };
  $("offset").onchange=()=>slice(state.k,Number.isFinite($("offset").valueAsNumber) ? $("offset").valueAsNumber : state.at);
  $("mid").onclick=()=>slice(state.k,state.base.bounds.center[state.k]);
  $("fit").onclick=()=>slice(state.k,state.at,true);
  $("center").onclick=()=>{set("pivot",state.base.bounds.center); slice(state.k,state.base.bounds.center[state.k]);update();};
  $("flip").onclick=()=>{set("vector",get("vector").map(x=>-x));update();};
  $("normal").onclick=()=>{set("vector",S.unitAxis(state.k));update();};
  for (const [id,key] of [["zero","rest"],["minimum","low"],["maximum","high"]]) {
    $(id).onclick=()=>{if (state.changes) {$("drive").value=$(key).value;drive();}};
  }
  for (const b of modal.querySelectorAll("[data-capture]")) b.onclick=()=>{
    const key=b.dataset.capture, angle=$("drive").valueAsNumber;
    if (key!=="rest") $(key+"-on").checked=true;
    $(key).value=angle;
    if (key==="low" && angle>$("rest").valueAsNumber || key==="high" && angle<$("rest").valueAsNumber)
      $("rest").value=angle;
    update(angle);
  };
  for (const b of modal.querySelectorAll("[data-travel]")) b.onclick=()=>{
    const span=Number(b.dataset.travel);
    const limited=Number.isFinite(span);
    $("low-on").checked=$("high-on").checked=limited;
    $("on").checked=true;
    if (limited) {
      $("low").value=-span; $("high").value=span;
      $("rest").value=clamp($("rest").valueAsNumber||0,-span,span);
    }
    update($("rest").valueAsNumber);
  };
  $("drive").oninput=drive;
  $("edit").onclick=()=>tab(false);
  $("test").onclick=()=>tab(true);
  $("reference").onchange=()=>{
    // Keep the draft of each candidate if the reference is switched back.
    const testing=state.testing;
    state.drafts.set(state.base,{pivot:get("pivot"),axis:get("vector"),guides:state.guides,
      enabled:$("on").checked,low:$("low").value,high:$("high").value,rest:$("rest").value,
      lowOn:$("low-on").checked,highOn:$("high-on").checked});
    reference();
    const saved=state.drafts.get(state.base);
    if (saved) {
      state.guides=saved.guides;
      set("pivot",saved.pivot); set("vector",saved.axis);
      $("on").checked=saved.enabled;
      $("low").value=saved.low;
      $("high").value=saved.high;
      $("rest").value=saved.rest;
      $("low-on").checked=saved.lowOn;
      $("high-on").checked=saved.highOn;
      guidesList();
    }
    if (testing && state.changes) tab(true);
  };
  $("mode").onchange=()=>{
    update();
    if ($("mode").value==="limits" && state.changes) tab(true);
  };
  $("back").onclick=()=>{state.guides.pop();guidesList();};
  $("clear").onclick=()=>{state.guides=[];guidesList();};
  for (const el of modal.querySelectorAll("[data-ax-tool]")) el.onclick=()=>setTool(el.dataset.axTool);
  for (const el of modal.querySelectorAll("[data-ax-normal]")) el.onclick=()=>{
    set("vector",S.unitAxis(+el.dataset.axNormal));update();
  };
  for (const el of modal.querySelectorAll("[data-ax-plane]")) el.onclick=()=>{
    const k=+el.dataset.axPlane;
    slice(k,state.base.bounds.center[k],true);
  };
  for (const el of [...fields.pivot,...fields.vector,$("on"),$("low-on"),$("high-on")]) el.oninput=()=>update();
  for (const key of ["low","high","rest"]) $(key).oninput=()=>update($(key).valueAsNumber);
  $("cancel").onclick=$("close").onclick=()=>modal.close();
  modal.oncancel=e=>{
    if (state.first) { e.preventDefault();setTool(state.tool); }
  };
  modal.onkeydown=e=>{
    if ((e.ctrlKey || e.metaKey) && e.key.toLowerCase()==="s") {
      e.preventDefault();
      message("请先应用到零件，再保存工程。");
    }
  };
  modal.onclose=()=>{
    state=null;
    preview.update({batches:[],dimensions:{width:1,height:1,length:1},span:1,stations:[0]},[]);
  };
  $("save").onclick=()=>{
    if (state.changes && state.apply(state.changes)) modal.close();
  };

  function open({targets,rows,model,apply,start,defaultMode="auto",origin,limitsOnly=false}) {
    origin??=[0,1,2].map(k=>(Math.min(...rows.map(r=>r.bounds.low[k]))+Math.max(...rows.map(r=>r.bounds.high[k])))/2);
    state={targets,rows,model,apply,start,origin,tool:"point",drafts:new Map()};
    $("reference").replaceChildren(...targets.map((r,i)=>new Option((i+1)+" · "+r.name+"　["+r.bounds.center.map(format).join(", ")+"]",String(i))));
    $("reference").value="0";
    const keepAxes=targets.length>1 && targets.every(row=>row.joint);
    $("mode").querySelector('[value="limits"]').disabled=!keepAxes;
    $("mode").value=limitsOnly && keepAxes && defaultMode!=="one" ? "limits" : defaultMode;
    $("batch").hidden=targets.length===1;
    preview.view("iso");
    reference();
    modal.showModal();
    if (limitsOnly && state.changes) tab(true);
    paint();
  }
  Shipyard.sectionEditor={open,active:()=>modal.open};
})();
