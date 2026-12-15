// The dial always looks down the positive joint axis. Angles increase
// counter-clockwise. Distinct handle radii keep coincident stops editable.
(() => {
  "use strict";
  const rad=Math.PI/180, size=260, center=size/2;
  const colors={low:"#80bfff",high:"#ffb16f",rest:"#72e1c2",drive:"#ffffff"};
  const radii={low:87,high:106,rest:68};
  const pos=(degrees,r)=>[center-r*Math.sin(degrees*rad),center-r*Math.cos(degrees*rad)];
  const clamp=(n,lo,hi)=>Math.max(lo,Math.min(n,hi));
  const fmt=n=>Number(n.toFixed(2))+"°";
  const wrap=d=>((d+180)%360+360)%360-180;
  function dial(canvas,output,change) {
    const ctx=canvas.getContext("2d");
    let values,drag;
    function draw({minDeg:low,maxDeg:high,restDeg:rest,enabled},drive) {
      values={low,high,rest,enabled,drive};
      const start=low??(high===null ? -180 : high-360), end=high??start+360;
      ctx.setTransform(2,0,0,2,0,0);
      ctx.clearRect(0,0,size,size);
      function stroke(color,width=1) {
        ctx.lineWidth=width;ctx.strokeStyle=color;ctx.stroke();
      }
      function line(p,q,color,w) {
        ctx.beginPath();ctx.moveTo(...p);ctx.lineTo(...q);stroke(color,w);
      }
      function arc(r,a,b,color,w) {
        ctx.beginPath();
        ctx.arc(center,center,r,(-90-b)*rad,(-90-a)*rad);
        stroke(color,w);
      }
      function dot(p,r,color) {
        ctx.fillStyle=color;ctx.beginPath();ctx.arc(...p,r,0,Math.PI*2);ctx.fill();
      }
      function text(label,p,color,font) {
        ctx.fillStyle=color;ctx.font=font+" Consolas, monospace";
        ctx.textAlign="center";ctx.textBaseline="middle";
        ctx.fillText(label,...p);
      }
      arc(96,0,360,"#344354",12);
      if (enabled) arc(96,start,end,"#388a80",12);
      for (let deg=-180;deg<180;deg+=5) {
        const major=deg%30===0;
        line(pos(deg,major ? 79 : 83),pos(deg,86),major ? "#a3b9c9" : "#596b7c",1);
        if (deg%90===0) text(deg===-180 ? "180°" : fmt(deg),pos(deg,deg%180===0 ? 119 : 114),"#b9c9d6","11px");
      }
      for (const key of ["low","high","rest"]) {
        const value=values[key];
        if (value===null) continue;
        const p=pos(value,radii[key]),color=colors[key];
        line(pos(value,54),pos(value,102),color,1.8);
        dot(p,7,"#0a1119");
        dot(p,5.5,color);
      }
      line(pos(drive,42),pos(drive,96),colors.drive,1.8);
      dot(pos(drive,96),3,colors.drive);
      text(fmt(drive),[center,center-5],"#edf6ff","bold 19px");
      text(enabled ? "当前角" : "锁定",[center,center+15],"#92acbe","11px");
      output.textContent=!enabled ? "固定于 "+fmt(rest) : low===null && high===null ?
        "自由旋转" : low===null ? "最大 "+fmt(high) : high===null ? "最小 "+fmt(low) : "允许行程 "+fmt(high-low);
    }
    function pointer(e) {
      const rect=canvas.getBoundingClientRect();
      const x=(e.clientX-rect.left)*size/rect.width,y=(e.clientY-rect.top)*size/rect.height;
      return {x,y,angle:Math.atan2(center-x,center-y)/rad};
    }
    function move(e) {
      if (!drag || drag.id!==e.pointerId) return;
      const {angle}=pointer(e);
      const {low,high,rest}=values;
      const [min,max]=Shipyard.joints.range({minDeg:low,maxDeg:high,restDeg:rest});
      const bounds={
        low:[Math.max(-360,(high??rest)-360),rest],
        high:[rest,Math.min(360,(low??rest)+360)],
        rest:[Math.max(-360,low??-360),Math.min(360,high??360)],
        drive:[min,max],
      }[drag.key];
      const step=e.shiftKey ? 5 : e.altKey ? .1 : 1;
      const unwrapped=drag.value+wrap(angle-drag.angle);
      const next=clamp(Number((Math.round(unwrapped/step)*step).toFixed(2)),...bounds);
      change(drag.key,next);
      drag.value=clamp(unwrapped,...bounds);
      drag.angle=angle;
    }
    canvas.onpointerdown=e=>{
      if (!values || e.button!==0 || drag) return;
      const {x,y,angle}=pointer(e);
      let key="drive", threshold=13;
      for (const candidate of ["low","high","rest"]) {
        if (values[candidate]===null) continue;
        const [u,v]=pos(values[candidate],radii[candidate]);
        const d=Math.hypot(u-x,v-y);
        if (d<threshold) {key=candidate;threshold=d;}
      }
      if (key==="drive" && (!values.enabled || Math.hypot(x-center,y-center)<42)) return;
      canvas.setPointerCapture(e.pointerId);
      drag={id:e.pointerId,key,value:values[key],angle};
      if (key==="drive") {
        drag.angle=values.drive;
        move(e);
      }
    };
    canvas.onpointermove=move;
    canvas.onlostpointercapture=()=>{drag=null;};
    return draw;
  }
  Shipyard.rotationDial=dial;
})();
