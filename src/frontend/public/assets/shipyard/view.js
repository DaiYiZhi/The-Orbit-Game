(() => {
  "use strict";
  const tau = 2*Math.PI;
  const views = { iso: [.66, .46], side: [0, 0], top: [0, Math.PI/2], rear: [Math.PI/2, 0] };
  const dot = (x,y,z,v) => x*v[0]+y*v[1]+z*v[2];
  const clamp = (n,lo,hi) => Math.max(lo,Math.min(hi,n));

  // Orthographic software rasterizer. It also runs in browsers without WebGL.
  // The depth and object buffers give exact picking on the visible triangles.
  function rasterize(target, batch, basis, shift, id, color, material) {
    const {width, height, depth, ids, pixels} = target;
    const {right, up, eye, scale, cx, cy} = basis;
    const [red, green, blue] = color;
    const light = material === "light";
    const metal = ["steel","ink","bronze"].includes(material);
    const p = new Float64Array(15);
    for (let start = 0; start < batch.length; start += 18) {
      for (let j = 0; j < 3; j++) {
        const i = start+j*6, out = j*5;
        const x = batch[i], y = batch[i+1], z = batch[i+2]+shift;
        p[out] = cx + scale*dot(x,y,z,right);
        p[out+1] = cy - scale*dot(x,y,z,up);
        p[out+2] = scale*dot(x,y,z,eye);
      }
      const bx = p[5]-p[0], by = p[6]-p[1], dx = p[10]-p[0], dy = p[11]-p[1];
      const area = bx*dy-by*dx;
      if (area >= -1e-7) continue;
      const x0 = Math.max(0,Math.ceil(Math.min(p[0],p[5],p[10])));
      const x1 = Math.min(width-1,Math.floor(Math.max(p[0],p[5],p[10])));
      const y0 = Math.max(0,Math.ceil(Math.min(p[1],p[6],p[11])));
      const y1 = Math.min(height-1,Math.floor(Math.max(p[1],p[6],p[11])));
      if (x0 > x1 || y0 > y1) continue;
      for (let j = 0; j < 3; j++) {
        const i = start+j*6, out = j*5;
        const nx = batch[i+3], ny = batch[i+4], nz = batch[i+5];
        const x = dot(nx,ny,nz,right), y = dot(nx,ny,nz,up), z = dot(nx,ny,nz,eye);
        const key = Math.max(0,-.46*x+.76*y+.46*z);
        const fill = Math.max(0,.85*x+.32*y+.32*z);
        const rim = (1-clamp(z,0,1))**3;
        const specular = Math.max(0,-.27*x+.44*y+.855*z)**(metal ? 30 : 16);
        p[out+3] = light ? 1 : .44+.64*key+.19*fill+.055*y;
        p[out+4] = light ? 25 : rim*35 + (metal ? 82 : 36)*specular;
      }
      for (let y = y0; y <= y1; y++) {
        let index = y*width+x0;
        let b = ((x0-p[0])*dy-(y-p[1])*dx)/area;
        let c = (bx*(y-p[1])-by*(x0-p[0]))/area;
        for (let x = x0; x <= x1; x++,index++,b+=dy/area,c-=by/area) {
          const a = 1-b-c;
          if (a < -1e-6 || b < -1e-6 || c < -1e-6) continue;
          const z = p[2]*a+p[7]*b+p[12]*c;
          if (depth[index] > z) continue;
          depth[index] = z;
          ids[index] = id;
          const diffuse = a*p[3]+b*p[8]+c*p[13];
          const shine = a*p[4]+b*p[9]+c*p[14];
          const dst = index*4;
          pixels[dst] = red*diffuse + shine*.77;
          pixels[dst+1] = green*diffuse + shine;
          pixels[dst+2] = blue*diffuse + shine*1.27 + 4;
          pixels[dst+3] = 255;
        }
      }
    }
  }

  function finish(target, selected, ratio) {
    const {width, height, depth, ids, pixels} = target;
    const step = Math.max(1,Math.round(ratio));
    const reach = step*4;
    const neighbors = [-step,step,-step*width,step*width];
    const samples = [-reach,reach,-reach*width,reach*width];
    for (let y = 0; y < height; y++) {
      for (let x = 0, i = y*width; x < width; x++, i++) {
        if (!ids[i]) continue;
        const k = i*4;
        if (selected && ids[i] === selected && neighbors.some(j => ids[i+j] !== selected)) {
          pixels[k] = 255;
          pixels[k+1] = 164;
          pixels[k+2] = 86;
          continue;
        }
        // Darken creases at depth discontinuities.
        let shade = 1;
        for (const j of samples) {
          if (depth[i+j] > depth[i]+reach*1.45) shade -= .12;
        }
        if (shade < 1) {
          pixels[k] *= shade;
          pixels[k+1] *= shade;
          pixels[k+2] *= shade;
        }
      }
    }
  }

  function viewport(canvas, onPick, onView) {
    const ctx = canvas.getContext("2d");
    let mesh, selected, parts, target, pending, drag;
    let [yaw,pitch] = views.iso;
    let panX = 0, panY = 0, zoom = 1, ratio = 1, hidden = false, exploded = false;

    function draw() {
      pending = 0;
      if (!mesh || !canvas.clientWidth || !canvas.clientHeight) return;
      const w = canvas.clientWidth, h = canvas.clientHeight;
      ratio = Math.min(drag ? 1 : 2, Math.sqrt(3200000/(w*h)));
      const width = Math.round(w*ratio), height = Math.round(h*ratio);
      if (canvas.width !== width || canvas.height !== height || !target) {
        canvas.width = width;
        canvas.height = height;
        const frame = ctx.createImageData(width,height);
        target = { width, height, frame, pixels: frame.data,
          ids: new Uint8Array(width*height), depth: new Float32Array(width*height) };
      }
      const right = [Math.sin(yaw),0,Math.cos(yaw)];
      const up = [Math.cos(yaw)*Math.sin(pitch),Math.cos(pitch),-Math.sin(yaw)*Math.sin(pitch)];
      const eye = Shipyard.cross(right,up);
      const gap = exploded ? mesh.span*.38/mesh.stations.length : 0;
      const half = (mesh.stations.length-1)/2;
      const dimensions = mesh.dimensions;
      const span = v => Math.abs(v[0])*dimensions.width + Math.abs(v[1])*dimensions.height
        + Math.abs(v[2])*(dimensions.length+gap*2*half);
      const scale = Math.min(w*.89/span(right), h*.70/span(up))*zoom;
      const cx = w/2+panX, cy = h*.49+panY;
      const basis = { right, up, eye, scale: scale*ratio, cx: cx*ratio, cy: cy*ratio };
      target.projection = { ...basis, gap, half };
      target.depth.fill(-Infinity);
      target.ids.fill(0);
      target.pixels.fill(0);
      for (const batch of mesh.batches) {
        if (batch.shell && hidden) continue;
        const id = parts.indexOf(batch.part)+1;
        rasterize(target,batch.vertices,basis,(batch.index-half)*gap,id,
          Shipyard.rgb(mesh.materials[batch.material]),batch.material);
      }
      finish(target,parts.indexOf(selected)+1,ratio);
      ctx.putImageData(target.frame,0,0);
      ctx.setTransform(ratio,0,0,ratio,0,0);
      drawScale(w,h,scale);
      drawAxes(w,h,right,up);
      if (!exploded && !hidden && zoom <= 1.2 && Math.abs(right[2]) > .4) {
        drawDimension(cx,cy,scale,h,dimensions,right,up);
      }
    }

    function line(x,y,u,v,color) {
      ctx.beginPath();
      ctx.strokeStyle = color;
      ctx.moveTo(x,y);
      ctx.lineTo(u,v);
      ctx.stroke();
    }

    function drawAxes(w,h,right,up) {
      const ox = 46, oy = h-46;
      ctx.textAlign = "center";
      ctx.font = "bold 11px Consolas, monospace";
      ctx.lineWidth = 1.35;
      for (let i = 0; i < 3; i++) {
        const color = ["#ec8b77","#8dd9b3","#7bb7fa"][i];
        const x = right[i], y = -up[i];
        if (Math.hypot(x,y) < .22) continue;
        line(ox,oy,ox+26*x,oy+26*y,color);
        ctx.fillStyle = color;
        ctx.fillText("XYZ"[i],ox+36*x,oy+36*y+3);
      }
      ctx.beginPath();
      ctx.arc(ox,oy,3,0,tau);
      ctx.fillStyle = "#dbe5ec";
      ctx.fill();
    }

    function drawScale(w,h,scale) {
      let metres = 10**Math.floor(Math.log10(94/scale));
      if (metres*5*scale < 94) metres *= 5;
      else if (metres*2*scale < 94) metres *= 2;
      const x = w-24, y = h-23;
      ctx.lineWidth = 1;
      const color = "#8296a8";
      ctx.textAlign = "center";
      ctx.fillStyle = color;
      ctx.font = "11px Consolas, monospace";
      ctx.fillText(Number(metres.toPrecision(3))+" m",x-metres*scale/2,y-9);
      line(x-metres*scale,y,x,y,color);
      for (let j = 0; j <= 4; j++) {
        const u = x-metres*scale*j/4;
        line(u,y,u,y-(j%4 ? 3 : 6),color);
      }
    }

    function drawDimension(cx,cy,scale,h,dims,right,up) {
      const x = right[2], y = -up[2], distance = Math.hypot(x,y);
      const length = scale*dims.length*distance;
      if (length < 128 || h < 315) return;
      const offset = Math.max(dims.width,dims.height)*scale*.55+29;
      const sign = x > 0 ? 1 : -1;
      const angle = Math.atan2(y*sign,x*sign);
      ctx.save();
      ctx.translate(cx,cy);
      ctx.rotate(angle);
      ctx.translate(0,offset);
      ctx.font = "12px Consolas, monospace";
      ctx.lineWidth = 1;
      ctx.textAlign = "center";
      const label = Number(dims.length.toFixed(3))+" m";
      const padding = ctx.measureText(label).width/2+10;
      for (const end of [-1,1]) {
        const edge = end*length/2;
        line(edge,-14,edge,7,"#708598");
        line(edge,0,padding*end,0,"#506375");
        line(edge-3,3,edge+3,-3,"#c2d4dc");
      }
      ctx.fillStyle = "#acc3cf";
      ctx.fillText(label,0,4);
      ctx.restore();
    }

    function schedule() {
      if (!pending) pending = requestAnimationFrame(draw);
    }
    function setZoom(value,x,y) {
      const next = clamp(value,.2,10);
      panX = x-(x-panX)*next/zoom;
      panY = y-(y-panY)*next/zoom;
      zoom = next;
      schedule();
    }
    canvas.addEventListener("wheel", e => {
      e.preventDefault();
      setZoom(zoom*Math.exp(-e.deltaY*.0015),e.offsetX-canvas.clientWidth/2,e.offsetY-canvas.clientHeight*.49);
    }, {passive:false});
    canvas.addEventListener("contextmenu", e => e.preventDefault());
    canvas.addEventListener("pointerdown", e => {
      if (drag) return;
      canvas.setPointerCapture(e.pointerId);
      drag = { id: e.pointerId, x: e.clientX, y: e.clientY, yaw,pitch,panX,panY,
        pan: e.button !== 0 || e.shiftKey, moved: false };
    });
    canvas.addEventListener("pointermove", e => {
      if (e.pointerId !== drag?.id) return;
      const dx = e.clientX-drag.x, dy = e.clientY-drag.y;
      if (!drag.moved && Math.abs(dx)+Math.abs(dy) < 4) return;
      drag.moved = true;
      if (drag.pan) {
        panX = drag.panX+dx;
        panY = drag.panY+dy;
      } else {
        yaw = drag.yaw-dx*.009;
        pitch = clamp(drag.pitch+dy*.009,-Math.PI/2,Math.PI/2);
        onView(null);
      }
      schedule();
    });
    canvas.addEventListener("pointerup", e => {
      if (drag?.id === e.pointerId && !drag.moved && !drag.pan && target) {
        const x = Math.floor(e.offsetX*ratio), y = Math.floor(e.offsetY*ratio);
        const pixel = y*target.width+x, id = target.ids[pixel];
        if (!id) return;
        // Invert the orthographic projection at the visible surface, including
        // the optional display-only station offsets in exploded view.
        const { right,up,eye,cx,cy,scale,gap,half } = target.projection;
        const point = right.map((v,i) =>
          ((x-cx)*v+(cy-y)*up[i]+target.depth[pixel]*eye[i])/scale);
        const item = parts[id-1];
        if (!item.mounts) return onPick(item);
        const station = mesh.batches.find(b => b.part === item).index;
        const position = (point[2]-mesh.stations[station]-(station-half)*gap)/item.height;
        const angle = Math.atan2(point[0]+mesh.center[0],point[1]+mesh.center[1]);
        onPick(item,{angle,position:clamp(Math.round(position*100),0,100)});
      }
    });
    canvas.addEventListener("lostpointercapture", e => {
      if (drag?.id === e.pointerId) {
        const moved = drag.moved;
        drag = null;
        if (moved) schedule();
      }
    });
    new ResizeObserver(schedule).observe(canvas);
    function fit() {
      panX = panY = 0;
      zoom = 1;
      schedule();
    }
    return {
      update(model, active) {
        mesh = model;
        selected = active;
        parts = [...new Set(mesh.batches.map(batch => batch.part))];
        schedule();
      },
      layers(hide, explode) { hidden = hide; exploded = explode; schedule(); },
      view(key) { [yaw,pitch] = views[key]; onView(key); fit(); },
      zoomBy(factor) { setZoom(zoom*factor,0,0); },
      fit,
    };
  }
  Shipyard.viewport = viewport;
})();
