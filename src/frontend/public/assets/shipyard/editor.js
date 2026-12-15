(() => {
  "use strict";
  const { part, limit, labels, count, slots, colors, sides } = Shipyard;
  const $ = id => document.getElementById(id);
  const all = selector => document.querySelectorAll(selector);
  const icon = (key, style = "") => '<svg class="'+style+'" aria-hidden="true"><use href="#'+key+'"/></svg>';
  const number = value => String(Math.round(value*1000)/1000);
  const serial = n => String(n+1).padStart(2,"0");
  const history = [], future = [];
  let ship = Shipyard.initial(), index = 0, mount = -1, mesh, group;
  const sample = JSON.stringify(ship);
  let saved = sample;
  let hidden = false, exploded = false, placing = false;
  const section = () => ship.design.sections[index];
  const selected = () => mount < 0 ? section() : section().mounts[mount];
  const view = Shipyard.viewport($("view"), pick, key => {
    for (const button of all("[data-view]")) button.ariaPressed = String(button.dataset.view === key);
  });

  function notify(text, error = false) {
    $("status").textContent = text;
    $("status").classList.toggle("error",error);
  }
  function status() {
    try {
      Shipyard.checkID(ship.id);
      Shipyard.checkName(ship.name);
      if (saved !== JSON.stringify(ship)) notify("有未保存的修改");
      else notify(saved === sample ? "示例船型 · 点击模型或列表选择零件" : "已保存");
    } catch (e) { notify(e.message,true); }
  }
  function snapshot() {
    return { ship: structuredClone(ship), index, mount };
  }
  function change(edit, key = null) {
    place(false);
    if (!key || group !== key) {
      history.push(snapshot());
      if (history.length > 80) history.shift();
    }
    group = key;
    future.length = 0;
    edit();
    const note=ship.combat && Shipyard.combat.prune(ship,Shipyard.designParts(ship.design));
    refresh(!key,key !== $("id") && key !== $("name"));
    if (note) notify(note);
  }
  function restore(stack, other) {
    if (!stack.length) return;
    place(false);
    other.push(snapshot());
    ({ ship,index,mount } = stack.pop());
    group = null;
    refresh();
  }
  $("undoBtn").onclick = () => restore(history,future);
  $("redoBtn").onclick = () => restore(future,history);

  function place(active) {
    placing = active;
    $("placing").hidden = !active;
    $("view").classList.toggle("placing",active);
    if ($("relocate")) $("relocate").textContent = active ? "取消定位" : "在模型上点选位置";
  }
  $("placing").onclick = () => place(false);
  function pick(item, hit) {
    if (!placing) return select(item);
    if (item.type !== "tank" && item.type !== "engine") {
      notify("请选择燃料罐或发动机段的表面。",true);
      return;
    }
    const faces = ship.design.sides || 12;
    change(() => {
      const [rcs] = section().mounts.splice(mount,1);
      rcs.position = hit.position;
      rcs.face = (Math.round(hit.angle*faces/(2*Math.PI))+faces)%faces;
      index = ship.design.sections.indexOf(item);
      mount = item.mounts.push(rcs)-1;
    });
  }
  function select(item) {
    place(false);
    ship.design.sections.forEach((s,i) => {
      if (s === item || s.mounts.includes(item)) {
        index = i;
        mount = s.mounts.indexOf(item);
      }
    });
    group = null;
    refresh(true,false);
  }
  function move(to) {
    const sections = ship.design.sections;
    if (to < 0 || to >= sections.length || to === index || mount >= 0) return;
    change(() => {
      const [moved] = sections.splice(index,1);
      sections.splice(to,0,moved);
      index = to;
    });
  }

  function tree() {
    const { sections, sides } = ship.design;
    const nodes = document.createDocumentFragment();
    function row(item, i, j = -1) {
      const button = document.createElement("button");
      const child = j >= 0;
      button.className = "part"+(child ? " child" : "");
      button.ariaPressed = String(index === i && mount === j);
      const size = child ? "Ø "+number(item.diameter)+" · "+serial(item.face)+" 面"
        : number(item.width)+" × "+number(item.height)+" m";
      const title = labels[item.type] + (item.engines > 1 ? " × "+item.engines : "");
      button.innerHTML = (child ? "" : '<span class="num">'+serial(i)+'</span>') + icon(item.type)
        + '<span class="spec">'+title+'<small>'+size+'</small></span>'
        + (sides && item.covered ? icon("hull","coated") : "");
      button.onclick = () => select(item);
      if (!child) {
        button.draggable = true;
        button.ondragstart = e => {
          e.dataTransfer.setData("application/x-shipyard-section",String(i));
          e.dataTransfer.effectAllowed = "move";
        };
        button.ondragover = e => {
          if (e.dataTransfer.types.includes("application/x-shipyard-section")) e.preventDefault();
        };
        button.ondrop = e => {
          const from = e.dataTransfer.getData("application/x-shipyard-section");
          if (from === "" || !sections[Number(from)]) return;
          e.preventDefault();
          select(sections[Number(from)]);
          move(i);
        };
      }
      nodes.appendChild(button);
    }
    sections.forEach((s,i) => {
      row(s,i);
      s.mounts.forEach((m,j) => row(m,i,j));
    });
    $("tree").replaceChildren(nodes);
    const total = count(ship.design), child = mount >= 0;
    $("count").textContent = total+" / "+limit;
    $("forward").disabled = child || !index;
    $("backward").disabled = child || index === sections.length-1;
    $("copy").disabled = total+slots(selected()) > limit;
    $("remove").disabled = !child && !sections.some((s,i) => i !== index && s.type !== "gap");
    for (const button of all("[data-add]")) {
      button.disabled = total === limit || (["turret","rcs"].includes(button.dataset.add) && section().type === "gap");
    }
  }

  function addPart(item,source) {
    change(() => {
      if (source && ship.combat) {
        for (let i=0;i<(source.engines ?? 1);i++)
          Shipyard.combat.copyPart(ship.combat,Shipyard.engineKey(source,i),Shipyard.engineKey(item,i));
        source.mounts?.forEach((m,i)=>Shipyard.combat.copyPart(ship.combat,m.key,item.mounts[i].key));
      }
      if (item.type === "turret" || item.type === "rcs") {
        const faces = ship.design.sides || 12;
        const mounts = section().mounts;
        for (let i = 0; i < faces; i++) {
          if (!mounts.some(m => m.face === item.face && m.position === item.position)) break;
          item.face = (item.face+1)%faces;
        }
        mount = mounts.push(item)-1;
      } else {
        ship.design.sections.splice(++index,0,item);
        mount = -1;
      }
    });
  }
  for (const button of all("[data-add]")) button.onclick = () => addPart(part(button.dataset.add));
  $("forward").onclick = () => move(index-1);
  $("backward").onclick = () => move(index+1);
  $("copy").onclick = () => addPart(Shipyard.duplicate(selected()),selected());
  $("remove").onclick = () => change(() => {
    if (mount >= 0) {
      section().mounts.splice(mount,1);
      mount = -1;
    } else {
      ship.design.sections.splice(index,1);
      index = Math.min(index,ship.design.sections.length-1);
    }
  });

  function field(parent, obj, key, text, range, unit = "m", min = .01, max = 1000) {
    const wrapper = document.createElement("div");
    wrapper.className = "field";
    wrapper.innerHTML = '<label class="label-line">'+text+'<span class="value">'
      + '<input type="number" inputmode="decimal" step="any"><span>'+unit+'</span></span></label>'
      + '<input type="range">';
    parent.appendChild(wrapper);
    const [input,slider] = wrapper.querySelectorAll("input");
    const integer = unit === "台";
    Object.assign(input,{ min,max,value: obj[key],step: integer ? 1 : "any" });
    input.ariaLabel = text;
    slider.ariaLabel = text+"滑杆";
    Object.assign(slider,{ min, max: Math.min(max,Math.max(range,Math.ceil(obj[key]*1.25))),
      step: integer || unit === "%" ? 1 : .01 });
    function track() {
      slider.value = obj[key];
      const span = Number(slider.max)-min;
      slider.style.setProperty("--amount",(span ? 100*(slider.valueAsNumber-min)/span : 100)+"%");
    }
    track();
    input.oninput = () => {
      const n = input.valueAsNumber, valid = Number.isFinite(n) && n >= min && n <= max && (!integer || Number.isInteger(n));
      input.ariaInvalid = String(!valid);
      if (!valid) {
        notify(text+"范围为 "+min+" 至 "+max+" "+unit+"，暂时保留上一个有效值。",true);
        return;
      }
      change(() => obj[key] = n,input);
      slider.max = Math.min(max,Math.max(range,Math.ceil(n*1.25)));
      track();
    };
    input.onblur = () => {
      group = null;
      input.value = obj[key];
      input.ariaInvalid = "false";
      status();
    };
    input.onkeydown = e => { if (e.key === "Enter") input.blur(); };
    slider.oninput = () => {
      change(() => obj[key] = slider.valueAsNumber,slider);
      input.value = obj[key];
      track();
    };
    slider.onchange = () => { group = null; };
  }
  function toggle(parent, obj, key, label, disabled = false) {
    const wrapper = document.createElement("label");
    wrapper.className = "toggle";
    wrapper.textContent = label;
    const input = document.createElement("input");
    Object.assign(input,{ type: "checkbox", checked: obj[key], disabled });
    input.onchange = () => change(() => obj[key] = input.checked);
    wrapper.appendChild(input);
    parent.appendChild(wrapper);
  }
  function note(parent,text) {
    const p = document.createElement("p");
    p.className = "note";
    p.textContent = text;
    parent.appendChild(p);
  }
  function editAxes(item,limitsOnly=false) {
    view.rest();
    const J=Shipyard.joints;
    const rows=[];
    for (const [part,matrix] of mesh.frames) {
      const batches=mesh.batches.filter(b=>b.part===part);
      if (!batches.length) continue;
      let joint=part.joint;
      if (part.type==="turret") {
        joint={axis:[0,1,0],pivot:[0,0,0],parent:"",...joint,sweep:part.sweep,period:part.period};
      }
      rows.push({part,matrix,joint,batches,bounds:Shipyard.exchange.bounds(batches),
        obj:{definition:part.type},name:labels[part.type]+(part.face===undefined ? "" : " · "+serial(part.face)+" 面")});
    }
    const peers=section().mounts.filter(m=>m!==item && m.type===item.type);
    const targets=[item,...peers].map(p=>rows.find(r=>r.part===p));
    Shipyard.sectionEditor.open({rows,targets,limitsOnly,defaultMode:"one",origin:[-mesh.center[0],-mesh.center[1],0],
      model:()=>({...mesh,external:true}),apply:changes=>{
        change(()=>{for (const row of targets) if (changes.has(row.part.key)) row.part.joint=changes.get(row.part.key);});
        notify("已设置 "+changes.size+" 件的旋转轴与范围。");
        return true;
      }});
  }
  function inspector() {
    const item = selected(), type = item.type;
    const panel = $("inspector");
    $("serial").textContent = "№ "+serial(index)+(mount < 0 ? "" : "."+(mount+1));
    panel.innerHTML = '<div class="part-title">'+icon(type)+labels[type]+'</div>';
    if (["turret","rcs","engine"].includes(type)) {
      const edit=document.createElement("button");
      edit.id="axis-entry";
      edit.textContent="剖面设轴与限位";
      edit.onclick=()=>editAxes(item);
      const row=document.createElement("div"), limits=document.createElement("button");
      row.className="ax-entry-row";
      limits.id="travel-entry";
      limits.textContent="旋转约束";
      limits.onclick=()=>editAxes(item,true);
      row.append(edit,limits);
      panel.append(row);
      if (item.joint) note(panel,Shipyard.joints.describe(item.joint));
    }
    if (type === "turret" || type === "rcs") {
      if (type === "rcs") {
        const relocate = document.createElement("button");
        relocate.id = "relocate";
        relocate.textContent = "在模型上点选位置";
        relocate.onclick = () => place(!placing);
        panel.appendChild(relocate);
        field(panel,item,"diameter","喷口直径",2);
        field(panel,item,"height","喷口长度",2);
        const direction = document.createElement("label");
        direction.className = "label-line";
        direction.textContent = "喷口朝向";
        const select = document.createElement("select");
        for (const [key,label] of Object.entries(Shipyard.directions)) select.add(new Option(label,key));
        select.value = item.direction;
        select.onchange = () => change(() => item.direction = select.value);
        direction.appendChild(select);
        panel.appendChild(direction);
      } else {
        field(panel,item,"diameter","炮塔直径",5);
        field(panel,item,"barrelDiameter","炮管直径",1);
        field(panel,item,"barrelLength","炮管长度",10);
        field(panel,item,"sweep","接头半幅",180,"°",0,180);
        field(panel,item,"period","往返周期",30,"s",.25,600);
        note(panel,"默认沿安装面法线旋转。自定义转轴和限位可在剖面中设置。");
      }
      field(panel,item,"position","段内位置",100,"%",0,100);
      const label = document.createElement("label");
      label.className = "label-line";
      label.textContent = "安装面";
      const face = document.createElement("select");
      for (let i = 0; i < (ship.design.sides || 12); i++) {
        face.add(new Option(i === 0 ? "01 · 背部" : serial(i),String(i)));
      }
      face.value = item.face;
      face.onchange = () => change(() => item.face = Number(face.value));
      label.appendChild(face);
      panel.appendChild(label);
      note(panel,"附着于第 "+serial(index)+" 段，仅用于外观。位置从该段首端起算。");
    } else {
      if (type === "engine") {
        const max = Math.min(Shipyard.maxEngines,limit-count(ship.design)+item.engines);
        field(panel,item,"engines","发动机数量",max,"台",1,max);
      }
      field(panel,item,"width","宽度",12);
      field(panel,item,"height",type === "gap" ? "间隔长度" : "高度",20);
      if (type === "engine") field(panel,item,"spacing","喷口净距",2,"m",0,100);
      toggle(panel,item,"covered","包覆本段",!ship.design.sides);
      if (type === "gap") note(panel,"内部完全留空。宽度直接指定包壳直段的内切圆直径，不叠加净距。");
      else if (type === "engine") note(panel,"宽度为单台喷口直径。多台沿圆周排布，7 台起增加中心机。每台占一个零件名额。");
      else note(panel,"宽度为罐体直径，高度沿舰首至舰尾方向。");
    }
    $("shapeLabel").textContent = ship.design.sides ? ship.design.sides+" 棱柱" : "无";
    for (const button of all("[data-sides]")) button.ariaPressed = String(+button.dataset.sides === ship.design.sides);
    $("clearance").replaceChildren();
    if (ship.design.sides) field($("clearance"),ship.design,"clearance","包壳净距",2,"m",0,100);
    for (const button of all("[data-color]")) button.ariaPressed = String(button.dataset.color === ship.design.accent);
  }

  for (const n of sides) {
    const button = document.createElement("button");
    button.dataset.sides = n;
    button.ariaLabel = n ? n+" 棱柱" : "无包壳";
    const points = Array.from({length:n}, (_,i) => {
      const a = (i+.5)*2*Math.PI/n;
      return [12+10*Math.sin(a),12-10*Math.cos(a)].join(",");
    });
    button.innerHTML = '<svg viewBox="0 0 24 24">'+(n ? '<polygon points="'+points.join(" ")+'"/>'
      : '<circle cx="12" cy="12" r="9"/><path d="M6 18 18 6"/>')+'</svg>'+(n || "无");
    button.onclick = () => change(() => {
      const design = ship.design;
      Shipyard.setSides(design,n);
      if (n && !design.sections.some(s => s.covered)) section().covered = true;
      hidden = false;
    });
    $("shapes").appendChild(button);
  }
  colors.forEach((color,i) => {
    const button = document.createElement("button");
    button.ariaLabel = ["橙色","金色","青色","蓝色","红色","银色"][i];
    button.dataset.color = color;
    button.style.background = color;
    button.onclick = () => change(() => ship.design.accent = color);
    $("colors").appendChild(button);
  });

  function layers() {
    $("hide").disabled = !ship.design.sides || !ship.design.sections.some(s => s.covered);
    $("explode").disabled = ship.design.sections.length < 2;
    if ($("hide").disabled) hidden = false;
    if ($("explode").disabled) exploded = false;
    $("hide").ariaPressed = String(hidden);
    $("explode").ariaPressed = String(exploded);
    view.layers(hidden,exploded);
  }
  $("hide").onclick = () => { hidden = !hidden; layers(); };
  $("explode").onclick = () => { exploded = !exploded; layers(); };
  $("fitBtn").onclick = view.fit;
  $("zoomIn").onclick = () => view.zoomBy(1.25);
  $("zoomOut").onclick = () => view.zoomBy(.8);
  for (const button of all("[data-view]")) button.onclick = () => view.view(button.dataset.view);

  function refresh(full = true, geometry = true) {
    if (geometry) mesh = Shipyard.build(ship.design);
    $("specSummary").textContent=Shipyard.performance.summary(ship.hardware);
    view.update(mesh,selected());
    const segment = mesh.assembly[index];
    const sizes = [];
    if (section().type === "engine") sizes.push("整组外径 "+number(2*segment.radius)+" m");
    if (segment.profile) {
      const diameters = segment.profile.map(ring => number(2*ring[1]));
      sizes.push("本段壳径 "+diameters.filter((d,i) => d !== diameters[i-1]).join(" → ")+" m");
    }
    $("sectionSize").hidden = !sizes.length;
    $("sectionSize").textContent = sizes.join(" · ");
    for (const key of ["length","width","height"]) $(key).textContent = number(mesh.dimensions[key]);
    tree();
    layers();
    if (full) {
      inspector();
      const active = document.querySelector('.part[aria-pressed="true"]');
      const order = document.querySelector(".order");
      const box = active.getBoundingClientRect(), area = order.getBoundingClientRect();
      if (box.top < area.top) order.scrollTop += box.top-area.top;
      if (box.bottom > area.bottom) order.scrollTop += box.bottom-area.bottom;
    }
    for (const key of ["name","id"]) {
      const input = $(key);
      if (input.value !== ship[key]) input.value = ship[key];
      input.style.width = Math.max(7,Array.from(ship[key]).reduce((n,c) => n+(c.charCodeAt(0)>127 ? 2 : 1),4))+"ch";
    }
    $("undoBtn").disabled = !history.length;
    $("redoBtn").disabled = !future.length;
    status();
  }
  for (const key of ["name","id"]) {
    const input = $(key);
    input.oninput = () => change(() => ship[key] = input.value,input);
    input.onblur = () => { group = null; };
  }
  function download(blob,name) {
    const link = document.createElement("a");
    link.href = URL.createObjectURL(blob);
    link.download = name;
    link.click();
    setTimeout(() => URL.revokeObjectURL(link.href),30000);
    notify("已请求下载 "+name);
  }
  function markSaved() {
    saved = JSON.stringify(ship);
  }
  function validate() {
    try {
      Shipyard.checkID(ship.id);
      Shipyard.checkName(ship.name);
      Shipyard.hardware.normalize(ship.hardware,mesh.dimensions);
      if (ship.combat) Shipyard.combat.compile(ship.combat,Shipyard.combat.catalog(ship.hardware,Shipyard.designParts(ship.design)));
      return true;
    } catch (e) {
      notify(e.message,true);
      return false;
    }
  }
  function replaceProject(project) {
    change(() => {
      ship = project;
      index = 0;
      mount = -1;
      hidden = exploded = false;
    });
    view.view("iso");
  }
  $("new").onclick = () => {
    const project = Shipyard.initial();
    project.name = "新船型";
    project.id = "new-ship";
    project.design.sections = [part("tank")];
    project.design.sides = 0;
    replaceProject(project);
  };
  $("open").onclick = () => $("file").click();
  $("performanceBtn").onclick=()=>{
    view.rest();
    const tankCenters=ship.design.sections.flatMap((s,i)=>s.type==="tank" ?
      [{id:s.key,center:[-mesh.center[0],-mesh.center[1],mesh.stations[i]+s.height/2]}] : []);
    const item=selected();
    const focus=Array.from({length:item.engines ?? 1},(_,i)=>Shipyard.engineKey(item,i));
    Shipyard.performance.open({owner:ship,models:Shipyard.designParts(ship.design),focus,dims:mesh.dimensions,download,tankCenters,
      apply:(data,combat)=>change(()=>{ship.hardware=data; ship.combat=combat;})});
  };
  const studio=Shipyard.studio(()=>ship,download);
  $("assemblyBtn").onclick=()=>{view.rest();studio.show();};
  async function loadFile(file) {
    if (!file) return;
    if (studio.active() || /\.(glb|step|stp|shipdesign|togcad)$/i.test(file.name)) {
      studio.show(file);
      return;
    }
    try {
      if (file.size > 1024*1024) throw new Error("文件超过 1 MiB，请选择设计器保存的 ship.json。");
      const project = Shipyard.read(JSON.parse(await file.text()));
      replaceProject(project);
      markSaved();
      notify("已载入装配参数 · 可撤销返回原设计");
    } catch (e) {
      notify(e instanceof SyntaxError ? "无法解析 JSON，已保留原设计。" : e.message,true);
    }
  }
  $("file").onchange = () => {
    loadFile($("file").files[0]);
    $("file").value = "";
  };
  document.addEventListener("dragover", e => {
    if (e.dataTransfer.types.includes("Files")) e.preventDefault();
  });
  document.addEventListener("drop", e => {
    if (!e.dataTransfer.files.length) return;
    e.preventDefault();
    if (!dialog.open && !$("performance").open && !Shipyard.sectionEditor.active()) loadFile(e.dataTransfer.files[0]);
  });
  $("saveBtn").onclick = () => {
    if (!validate()) return;
    const doc = Shipyard.documentFor(ship,mesh);
    download(new Blob([JSON.stringify(doc,null,2)+"\n"],{type:"application/json"}),"ship.json");
    markSaved();
  };

  const dialog = $("package");
  let files;
  $("exportBtn").onclick = () => {
    if (!validate()) return;
    try { files = Shipyard.filesFor(ship,mesh); }
    catch (e) { notify(e.message,true); return; }
    $("folderName").textContent = ship.id+"/";
    $("message").textContent = "";
    dialog.showModal();
  };
  dialog.querySelector(".close").onclick = () => dialog.close();
  for (const button of all("[data-file]")) button.onclick = () => {
    const name = button.dataset.file;
    download(new Blob([files[name]]),name);
    if (name === "ship.json") markSaved();
  };
  $("download").onclick = () => {
    download(Shipyard.pack(ship.id,files),ship.id+".zip");
    markSaved();
    dialog.close();
  };
  async function existing(directory,name) {
    try {
      return await directory.getFileHandle(name);
    } catch (e) {
      if (e.name !== "NotFoundError") throw e;
      return null;
    }
  }
  async function saveToFolder(id,payload) {
    const root = await window.showDirectoryPicker({mode:"readwrite",id:"orbit-ships"});
    if (root.name !== "ships") throw new Error("请选择游戏数据目录里的 ships 文件夹。");
    if (await existing(root,id+".json")) throw new Error("已有同名旧版船型，请更换型号 ID。");
    const dir = await root.getDirectoryHandle(id,{create:true});
    const spec = await existing(dir,"ship.json");
    const model = await existing(dir,"model.glb");
    if (spec || model) {
      const prior = spec && await spec.getFile();
      if (!prior || prior.size > 1024*1024) throw new Error("目标包含其他文件，请更换型号 ID。");
      const doc = JSON.parse(await prior.text());
      if (doc?.id !== id || !doc?.extensions?.["orbit.shipyard"] || doc.visual?.model_path !== "model.glb") {
        throw new Error("已有其他来源的同名船型，请更换型号 ID。");
      }
      if (!confirm("覆盖 ships/"+id+"/ 中的 model.glb 和 ship.json？将写入当前设计中的飞船性能。")) return false;
    }
    // Publish the model first so a newly discovered catalogue entry is loadable.
    for (const name of ["model.glb","ship.json"]) {
      const handle = await dir.getFileHandle(name,{create:true});
      const stream = await handle.createWritable();
      await stream.write(payload[name]);
      await stream.close();
    }
    return true;
  }
  $("write").hidden = !window.showDirectoryPicker;
  $("write").onclick = async () => {
    const id = ship.id, payload = files, drawing = JSON.stringify(ship);
    $("message").textContent = "选择游戏数据目录下的 ships 文件夹。";
    $("write").disabled = true;
    try {
      if (await saveToFolder(id,payload)) {
        saved = drawing;
        notify("已写入 ships/"+id+"/");
        dialog.close();
      } else $("message").textContent = "已取消覆盖。";
    } catch (e) {
      $("message").textContent = e.name === "AbortError" ? "已取消选择。" : "未完成写入，请检查目标目录。"+e.message;
    } finally {
      $("write").disabled = false;
    }
  };
  document.addEventListener("keydown", e => {
    if (dialog.open || $("performance").open || Shipyard.sectionEditor.active() || studio.active() || e.isComposing) return;
    const key = e.key.toLowerCase();
    if (key === "escape" && placing) { place(false); return; }
    if ((e.ctrlKey || e.metaKey) && key === "s") {
      e.preventDefault();
      $("saveBtn").click();
      return;
    }
    if (e.target.matches("input:not([type=range]),select")) return;
    if (e.ctrlKey || e.metaKey) {
      if (key === "z" || key === "y") {
        e.preventDefault();
        $(key === "y" || e.shiftKey ? "redoBtn" : "undoBtn").click();
      }
    } else if (key === "delete") $("remove").click();
    else if (key === "f") view.fit();
  });
  window.addEventListener("beforeunload", e => {
    if (JSON.stringify(ship) !== saved || studio.dirty()) {
      e.preventDefault();
      e.returnValue = true;
    }
  });
  refresh();
})();
