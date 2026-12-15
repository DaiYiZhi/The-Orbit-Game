(() => {
  "use strict";
  function studio(currentShip,download) {
    const A=Shipyard.assembly, {check,encoder,nameOf}=Shipyard.exchange;
    const $=id=>document.getElementById("cad-"+id);
    const modal=document.getElementById("studio");
    if (location.protocol==="file:") {
      $("portable").hidden=true;
      if (!document.getElementById("step-source")) {
        $("advice").textContent="源码页可直接打开 GLB。STEP 请用启动页或下载的离线完整版。";
      }
    }
    const buttons=modal.querySelectorAll("[data-pose]");
    const past=[],future=[],hidden=new Set(),selected=new Set();
    let project=A.newProject(), scene=A.compose(project), viewModel, replacing, busy=false;
    let saved=project, color=false, ghost=false, explode=false, unknown=false, sourceScope=null;
    const view=Shipyard.viewport($("view"),pick,key=>{
      for (const btn of buttons) btn.ariaPressed=String(btn.dataset.pose===key);
    });
    const selection=()=>project.items.filter(p=>selected.has(p.key));
    const active=()=>selection()[0];
    const J=Shipyard.joints;
    let mating=null;
    function mate(mode=null) {
      mating=mode;
      $("mating").hidden=!mode;
      $("view").classList.toggle("placing",!!mode);
      view.pickSurface(!!mode);
      if (!mode) return;
      if (explode) $("explode").click();
      const text=mode==="pivot" ? "点击模型指定轴心" : mode==="start" ?
        "1 / 2　点击活动件上的接合点" : "2 / 2　点击基座上的接合点";
      $("mating").textContent=text+"　·　Esc 取消";
      status(text);
    }
    $("mating").onclick=()=>mate();
    const fmt=n=>Number(n.toPrecision(6)).toString();
    const dims=v=>v.map(fmt).join(" × ")+" m";
    function status(text,error=false) {
      $("status").textContent=text;
      $("status").classList.toggle("error",error);
    }
    function attempt(fn) {
      try { return fn(); }
      catch (e) { status(e.message,true); return false; }
    }
    function resetViews() {
      hidden.clear();
      $("axis").value="";
      $("plane").disabled=true;
      $("search").value="";
      unknown=false;
      $("unknown").ariaPressed="false";
      view.fit();
    }
    function select(items,multi=false) {
      if (mating) mate();
      sourceScope=null;
      if (!multi) selected.clear();
      const remove=multi && items.every(p=>selected.has(p.key));
      let revealed=false;
      for (const p of items) {
        if (remove) selected.delete(p.key);
        else {
          selected.add(p.key);
          if (hidden.delete(p.key)) revealed=true;
        }
      }
      if (revealed) view.fit();
      if (ghost || revealed) render();
      else view.select(selection());
      tree();
      properties();
    }
    function pick(item,hit) {
      if (busy) return;
      if (mating) {
        const child=active();
        if (!hit.normal || !child) return;
        if (mating==="start") {
          if (item!==child) return status("第一步请点击选中的活动件。",true);
          mate({from:hit.point});
          return;
        }
        const from=mating.from;
        if (from && item===child) return status("第二步请点击另一个零件作为基座。",true);
        const row=scene.rows.get(child), src=A.sourceOf(project,child);
        const anchor=J.local(row.matrix,from || hit.point);
        const axis=J.unit(J.local(row.matrix,hit.normal,true));
        mate();
        change((next,[p])=>{
          if (from) {
            const delta=J.sub(hit.point,from);
            p.move=J.add(p.move,src ? J.local(Shipyard.exchange.placement(src),delta,true) : delta);
          }
          p.joint={...child.joint,parent:item===child ? child.joint?.parent || "" : item.key,
            axis,pivot:anchor,...J.settings(child.joint)};
        },"旋转接头已对齐。拖动「驱动角度」或点击「▶ 动画」预览。");
        return;
      }
      select([item],hit.multi);
      $("tree").querySelector('[aria-pressed="true"]')?.scrollIntoView({block:"nearest"});
    }
    function showState(next,newScene,keys) {
      if (mating) mate();
      project=next;
      scene=newScene;
      selected.clear();
      const ids=new Set(next.items.map(p=>p.key));
      for (const id of keys) if (ids.has(id)) selected.add(id);
      if (!selected.size) {
        const first=next.items.find(p=>!hidden.has(p.key));
        if (first) selected.add(first.key);
      }
      $("name").value=project.name;
      $("id").value=project.id;
      $("undo").disabled=!past.length;
      $("redo").disabled=!future.length;
      $("save").disabled=!project.items.length;
      $("export").disabled=!project.items.length;
      $("rotate").hidden=!project.items.length;
      tree();
      properties();
      render();
    }
    const snapshot=()=>({project,keys:[...selected]});
    function change(fn,message="已更新装配 · 尚未保存",reset=false) {
      return attempt(()=>{
        const next=A.copy(project);
        const keys=fn(next,next.items.filter(item=>selected.has(item.key))) || [...selected];
        if (next.combat) {
          const note=Shipyard.combat.prune(next,A.models([...next.items,...next.unmatched]));
          if (note) message+=" "+note;
        }
        return commit(next,keys,message,reset);
      });
    }
    function commit(next,keys,message,reset) {
      const model=A.compose(next);
      past.push(snapshot());
      if (past.length>30) past.shift();
      future.length=0;
      if (reset) resetViews();
      showState(next,model,keys);
      status(message);
      return true;
    }
    function restore(from,to) {
      if (!from.length) return;
      const prev=from.pop();
      to.push(snapshot());
      resetViews();
      showState(prev.project,A.compose(prev.project),prev.keys);
      status(project===saved ? "工程已保存" : "已恢复装配");
    }
    $("undo").onclick=()=>restore(past,future);
    $("redo").onclick=()=>restore(future,past);
    for (const key of ["name","id"]) {
      $(key).onchange=()=>{
        if (!change(next=>{
          if (key==="name") Shipyard.checkName($(key).value);
          else Shipyard.checkID($(key).value);
          next[key]=$(key).value;
        })) $(key).value=project[key];
      };
    }

    function element(tag,text,cls) {
      const el=document.createElement(tag);
      if (text!==undefined) el.textContent=text;
      if (cls) el.className=cls;
      return el;
    }
    function action(parent,label,fn,cls) {
      const b=element("button",label,cls);
      b.type="button";
      b.onclick=fn;
      parent.append(b);
      return b;
    }
    function options(select,values) {
      for (const [key,label] of Object.entries(values)) select.add(new Option(label,key));
    }
    for (const [axis,name] of ["X","Y","Z"].entries()) {
      for (const sign of [-1,1]) {
        const label=name+(sign<0 ? "−" : "+");
        action($("turns"),label,()=>{
          const angle=$("angle");
          if (!angle.reportValidity() || !angle.valueAsNumber) return;
          const degrees=sign*angle.valueAsNumber;
          change(next=>A.rotateAll(next,scene,axis,degrees),
            "整船绕 "+name+" 轴旋转 "+degrees+"° · 舰首 −Z，背部 +Y");
        }).title="全部零件绕 "+name+" 轴"+(sign<0 ? "负向" : "正向")+"旋转";
      }
    }
    function render() {
      const items=project.items.filter(p=>!hidden.has(p.key));
      viewModel=A.renderModel(scene,items,{color,ghost:ghost && active(),explode});
      viewModel.external=true;
      $("empty").hidden=!!project.items.length;
      const {width,height,length}=viewModel.dimensions;
      $("dims").textContent=items.length ? "长 × 宽 × 高　"+dims([length,width,height])+"　·　"+scene.count/3+" 面"
        : project.items.length ? "全部隐藏 · 在装配树中点选恢复，Shift 追加" : "船头 −Z　·　背部 +Y　·　右舷 +X";
      cut();
    }
    function cut() {
      const axis=$("axis").value;
      $("plane").disabled=axis==="";
      $("plane").style.setProperty("--amount",$("plane").value+"%");
      const {width,height,length}=viewModel.dimensions;
      viewModel.cut=axis==="" ? null : {axis:+axis,at:($("plane").value/100-.5)*[width,height,length][axis]};
      view.update(viewModel,selection());
    }
    $("axis").onchange=cut;
    $("plane").oninput=cut;
    for (const button of buttons) button.onclick=()=>view.view(button.dataset.pose);
    $("fit").onclick=view.fit;
    $("in").onclick=()=>view.zoomBy(1.25);
    $("out").onclick=()=>view.zoomBy(.8);
    $("color").onclick=()=>{color=!color; $("color").ariaPressed=String(color); render();};
    $("ghost").onclick=()=>{ghost=!ghost; $("ghost").ariaPressed=String(ghost); render();};
    $("explode").onclick=()=>{explode=!explode; $("explode").ariaPressed=String(explode); render();};
    function hide(keys) {
      for (const k of keys) hidden.add(k);
      selected.clear();
      if (mating) mate();
      view.rest();
      tree(); properties(); render();
      status("从装配树点选可单独显示隐藏件，Shift 可连续添加。");
    }
    $("hide").onclick=()=>hide(selected);
    $("hide-all").onclick=()=>{
      $("axis").value="";
      hide(project.items.map(p=>p.key));
    };
    $("isolate").onclick=()=>{
      hidden.clear();
      for (const item of project.items) if (!selected.has(item.key)) hidden.add(item.key);
      tree(); render(); view.fit();
    };
    $("all").onclick=()=>{hidden.clear(); tree(); render(); view.fit();};

    function tree() {
      const root=$("tree"), search=$("search").value.trim().toLowerCase();
      const tree={children:new Map(),items:[]};
      let unclassified=0;
      for (const item of project.items) {
        const src=A.sourceOf(project,item), object=scene.rows.get(item).obj;
        if (item.type==="unknown") unclassified++;
        if (unknown && item.type!=="unknown") continue;
        const path=[src?.filename || "参数化与逻辑实体",...object.branch];
        if (search && ![item.name,A.types[item.type],...path].join(" ").toLowerCase().includes(search)) continue;
        let node=tree;
        for (const [i,group] of path.entries()) {
          const id=i===0 ? item.source || "local" : object.branchKeys?.[i-1] ?? group;
          if (!node.children.has(id)) node.children.set(id,{name:group,children:new Map(),items:[],members:[]});
          node=node.children.get(id);
          node.members.push(item);
        }
        node.items.push(item);
      }
      $("count").textContent=project.items.length+" 件 · "+unclassified+" 未分类";
      const fragment=document.createDocumentFragment();
      function visit(node,depth) {
        const occurrences=new Map();
        for (const child of node.children.values()) {
          const ordinal=(occurrences.get(child.name) || 0)+1;
          occurrences.set(child.name,ordinal);
          const btn=action(fragment,"",e=>select(child.members,e.shiftKey || e.ctrlKey),depth ? "group" : "group source");
          btn.append(element("span","▾ "+child.name+(ordinal>1 ? " · "+ordinal : "")),element("small",child.members.length));
          btn.style.paddingLeft=Math.min(55,6+depth*10)+"px";
          btn.title="选中整个分组 · "+child.name;
          visit(child,depth+1);
        }
        for (const item of node.items) {
          const b=action(fragment,"",e=>select([item],e.shiftKey || e.ctrlKey || e.metaKey),"cad-part");
          const dot=element("span","","dot");
          dot.style.background=A.colorOf(item.type);
          b.append(dot,element("span",(item.joint ? "↻ " : "")+(item.group ? "↳ " : "")+item.name),element("small",A.types[item.type]));
          b.title=item.name+" · "+A.roles[item.role]+(hidden.has(item.key) ? " · 点击显示并选中" : "");
          b.ariaPressed=String(selected.has(item.key));
          b.classList.toggle("hidden-part",hidden.has(item.key));
          b.style.paddingLeft=Math.min(60,6+depth*10)+"px";
        }
      }
      visit(tree,0);
      root.replaceChildren(fragment);
    }
    $("search").oninput=tree;
    $("unknown").onclick=()=>{unknown=!unknown; $("unknown").ariaPressed=String(unknown); tree();};

    function editAxes(limitsOnly=false) {
      if (mating) mate();
      view.rest();
      const rows=project.items.map(part=>({...scene.rows.get(part),part,name:part.name,joint:part.joint}));
      const byKey=new Map(rows.map(row=>[row.part.key,row]));
      const targets=[...selected].map(key=>byKey.get(key)).filter(Boolean);
      const cut=viewModel.cut;
      Shipyard.sectionEditor.open({rows,targets,limitsOnly,
        start:cut ? {axis:cut.axis,at:cut.at+viewModel.center[cut.axis]} : null,
        model:()=>A.renderModel(scene,project.items.filter(p=>!hidden.has(p.key) || selected.has(p.key)),{color}),
        apply:changes=>change(next=>{
          for (const part of next.items) if (changes.has(part.key)) part.joint=changes.get(part.key);
        },"已更新 "+changes.size+" 件的轴心和限位。可撤销。"),
      });
    }

    function properties() {
      const target=$("properties"), items=selection(), item=items[0];
      target.replaceChildren();
      $("selection").textContent="已选 "+items.length;
      $("hide").disabled=$("isolate").disabled=!item;
      $("hide-all").disabled=!project.items.length;
      const missing=$("missing");
      missing.replaceChildren();
      missing.hidden=!project.unmatched.length;
      if (!missing.hidden) {
        missing.append(element("h2","待重新关联"),element("p","选择一个新对象，再点击旧标注进行关联。"));
        for (const old of project.unmatched) {
          action(missing,old.name,()=>change((next,[dest])=>{
            const p=next.unmatched.splice(next.unmatched.findIndex(x=>x.key===old.key),1)[0];
            for (const o of next.items) if (o.joint?.parent===dest.key) o.joint.parent=p.key;
            if (p.joint && !next.items.some(o=>o.key===p.joint.parent)) p.joint.parent="";
            Object.assign(dest,p,{source:dest.source,slot:dest.slot});
            return [p.key];
          })).disabled=items.length!==1 || !!item.solid;
        }
      }
      const note=text=>target.append(element("p",text));
      if (!item) {
        note("选择对象或子装配体进行标注。选择同型件可以一次修改多个实例。");
        note("可见外观、结构与装饰会进入游戏模型。逻辑容积、占用空间、原点与安装点仅保留描述。");
        return;
      }
      const row=scene.rows.get(item), source=A.sourceOf(project,item);
      const selectedBounds=Shipyard.exchange.bounds(items.flatMap(p=>scene.rows.get(p).batches));
      const controls=()=>{
        const box=element("div",undefined,"cad-controls");
        target.append(box);
        return box;
      };
      function field(text,input,handler) {
        const label=element("label",text);
        input.ariaLabel=text;
        if (handler) input.onchange=()=>handler(input.value);
        label.append(input);
        target.append(label);
      }
      function dropdown(text,key,choices) {
        const select=element("select");
        options(select,choices);
        if (items.some(p=>p[key]!==item[key])) select.add(new Option("多种取值","",true,true));
        else select.value=item[key];
        field(text,select,value=>{
          if (value) change((next,list)=>{
            for (const p of list) p[key]=value;
            if (key==="type") {
              const groups=new Set(list.map(p=>p.group).filter(Boolean));
              for (const p of next.items) if (groups.has(p.group)) p[key]=value;
            }
          });
        });
      }
      function numeric(n,min,max,fn) {
        const input=element("input");
        Object.assign(input,{type:"number",step:"any",value:fmt(n),min,max});
        input.onchange=()=>{
          if (input.value==="" || !input.checkValidity()) {
            status("数值应在 "+min+" 至 "+max+" 之间。",true);
            input.value=fmt(n);
          } else fn(input.valueAsNumber);
        };
        return input;
      }
      function triple(title,values,min,max,fn) {
        note(title);
        const box=element("div",undefined,"cad-vector");
        for (let i=0;i<3;i++) {
          const label=element("label","XYZ"[i]);
          const input=numeric(values[i],min,max,value=>fn(i,value));
          input.ariaLabel=title+" "+"XYZ"[i];
          label.append(input);
          box.append(label);
        }
        target.append(box);
      }
      function jointPanel() {
        const joint=item.joint;
        const anchor=item.solid ? [0,0,0] : J.local(row.matrix,row.bounds.center);
        const buttons=controls();
        action(buttons,"两点装配",()=>mate("start"),"primary").title="选活动件与基座上的两个点，移动对齐并取基座法线为轴";
        if (!joint) {
          action(buttons,"＋ 旋转接头",()=>change((next,[p])=>{
            p.joint={parent:"",pivot:anchor,axis:[0,1,0],...J.settings()};
          }));
          return;
        }
        action(buttons,"点选轴心",()=>mate("pivot"));
        action(buttons,"解除",()=>change((next,[p])=>{delete p.joint;}));
        if (item.group && project.items.some(p=>p!==item && p.group===item.group)) {
          action(controls(),"同组刚性跟随",()=>change((next,[p])=>{
            for (const member of next.items) {
              if (member.group===p.group && member!==p) {
                member.joint={parent:p.key,axis:[0,1,0],pivot:[0,0,0],sweep:0,period:6};
              }
            }
          },"同组其余对象随主接头运动，不额外旋转。"));
        }
        const section=element("details");
        section.open=true;
        section.append(element("summary","旋转接头 · 仅用于外观"));
        target.append(section);
        const start=target.childElementCount;
        const parent=element("select");
        parent.add(new Option("船体坐标系",""));
        project.items.forEach((p,i)=>{
          if (p!==item) parent.add(new Option((i+1)+" · "+p.name,p.key));
        });
        parent.value=joint.parent;
        const update=(key,v)=>change((next,[p])=>{p.joint[key]=v;});
        field("基座",parent,v=>{if (!update("parent",v)) parent.value=joint.parent;});
        const axes=element("select");
        options(axes,{x:"局部 X",y:"局部 Y",z:"局部 Z",custom:"自定义 / 面法线"});
        axes.value=["x","y","z"].find((_,i)=>joint.axis[i]===1 && Math.hypot(...joint.axis)===1) || "custom";
        field("接头转轴",axes,v=>{
          if (v!=="custom") update("axis",["x","y","z"].map(k=>Number(k===v)));
          else advanced.open=true;
        });
        const advanced=element("details");
        advanced.append(element("summary","局部轴心与轴向"));
        const coordStart=target.childElementCount;
        for (const [key,label] of [["pivot","接头轴心 m"],["axis","接头方向"]]) {
          triple(label,joint[key],-1e7,1e7,(i,n)=>{
            const v=joint[key].slice();
            v[i]=n;
            if (!update(key,v)) properties();
          });
        }
        while (target.childElementCount>coordStart) advanced.append(target.children[coordStart]);
        target.append(advanced);
        field("往返半幅 °",numeric(joint.sweep,0,180,n=>update("sweep",n)));
        field("周期 s",numeric(joint.period,.25,600,n=>update("period",n)));
        const slider=element("input");
        const [lo,hi]=J.range(joint), rest=J.rest(joint);
        Object.assign(slider,{type:"range",min:lo,max:hi,step:"any",value:rest,disabled:joint.enabled===false || lo===hi});
        const reset=()=>{
          slider.value=rest;
          readout.textContent=rest+"°";
          slider.style.setProperty("--amount",(rest-lo)/(hi-lo || 1)*100+"%");
        };
        const readout=element("span");
        reset();
        slider.oninput=()=>{
          readout.textContent=Number(slider.valueAsNumber.toFixed(2))+"°";
          slider.style.setProperty("--amount",(slider.valueAsNumber-lo)/(hi-lo || 1)*100+"%");
          view.drive(item.key,slider.valueAsNumber);
        };
        field("驱动角度",slider);
        slider.parentElement.append(readout);
        action(controls(),"复位预览",()=>{view.rest();reset();});
        note(J.describe(joint)+"。半幅只影响循环预览。");
        while (target.childElementCount>start) section.append(target.children[start]);
      }
      const title=element("input");
      title.value=item.name;
      title.maxLength=100;
      field(items.length===1 ? "部件名称" : "批量命名",title,name=>change((next,list)=>{
        list.forEach((p,i)=>p.name=nameOf(name+(list.length>1 ? " "+(i+1) : ""),p.name));
      }));
      dropdown("部件类型","type",A.types);
      dropdown("实体用途","role",A.roles);
      const axisButtons=element("div",undefined,"ax-entry-row");
      target.append(axisButtons);
      action(axisButtons,"剖面设轴与限位"+(items.length>1 ? " · "+items.length+" 件" : ""),()=>editAxes(),"axis-entry");
      action(axisButtons,"旋转约束",()=>editAxes(true),"travel-entry");
      if (items.length===1) jointPanel();
      note("选区 XYZ　"+dims(selectedBounds.size));
      if (!items.some(A.visible)) note("仅作逻辑标注，不进入游戏外观。");
      const group=controls();
      const same=project.items.filter(p=>p.source===item.source && scene.rows.get(p).obj.definition===row.obj.definition);
      action(group,"选同型件 · "+same.length,()=>select(same)).disabled=same.length<2;
      action(group,"合为一件",()=>change((next,list)=>{
        const key=A.token();
        Shipyard.combat.copyPart(next.combat,list[0].group || list[0].key,key);
        for (const p of list) { p.group=key; p.type=list[0].type; }
      },"已合为同一逻辑部件，名称、类型和性能取第一项。")).disabled=items.length<2;
      if (item.group) {
        const g=controls();
        action(g,"选中关联对象",()=>select(project.items.filter(p=>p.group===item.group)));
        action(g,"解除关联",()=>change((next,list)=>{
          for (const p of list) {
            if (p.group) Shipyard.combat.copyPart(next.combat,p.group,p.key);
            p.group="";
          }
        },"已解除关联，拆出的部件各自沿用原组的性能。"));
      }
      const tools=controls();
      action(tools,"复制",()=>change((next,list)=>{
        const copies=list.map(p=>({...structuredClone(p),key:A.token(),group:"",name:p.name.slice(0,94)+" 副本"}));
        const refs=new Map(list.map((p,i)=>[p.key,copies[i].key]));
        const groups=new Map();
        list.forEach((p,i)=>{
          if (p.group) {
            if (!groups.has(p.group)) groups.set(p.group,A.token());
            copies[i].group=groups.get(p.group);
          }
          Shipyard.combat.copyPart(next.combat,p.group || p.key,copies[i].group || copies[i].key);
        });
        for (const p of copies) if (p.joint && refs.has(p.joint.parent)) p.joint.parent=refs.get(p.joint.parent);
        copies.forEach(p=>p.move[0]+=selectedBounds.size[0]*1.1 || .1);
        next.items.push(...copies);
        return copies.map(p=>p.key);
      }));
      action(tools,"移除",()=>change(next=>{
        next.items=next.items.filter(p=>!selected.has(p.key));
        for (const p of next.items) if (p.joint && selected.has(p.joint.parent)) p.joint.parent="";
        next.sources=next.sources.filter(s=>next.items.some(p=>p.source===s.key));
        return [];
      }));
      action(tools,"拟合占用盒",()=>addSolid("box",selectedBounds));
      target.append(element("hr"));
      if (item.solid && items.length===1) {
        target.append(element("h2",A.solids[item.solid]));
        if (item.solid==="box") {
          triple("尺寸 m",item.size,.0001,100000,(i,n)=>change((next,[p])=>{p.size[i]=n;}));
        } else {
          const dimension=(k,n)=>change((next,[p])=>{p.size[k]=n;p.size[1]=p.size[0];if(p.solid==="sphere") p.size[2]=n;});
          const diameter=numeric(item.size[0],.0001,100000,n=>dimension(0,n));
          field("直径 m",diameter);
          if (item.solid!=="sphere") {
            const length=numeric(item.size[2],.0001,100000,n=>dimension(2,n));
            field("长度 m",length);
          }
        }
      }
      const sourceSelected=source && items.every(p=>p.source===source.key);
      const scope=element("select");
      options(scope,{item:"所选实例"});
      if (sourceSelected) options(scope,{source:"整份模型"});
      if (sourceSelected && sourceScope===source.key) scope.value="source";
      const panel=element("div");
      function position() {
        panel.replaceChildren();
        const all=scope.value==="source", o=all ? source : item;
        const update=(key,i,n)=>change((next,list)=>{
          const targets=all ? [A.sourceOf(next,list[0])] : list;
          for (const p of targets) {
            if (key==="scale") p.scale=n;
            else p[key][i]=n;
          }
        });
        const start=target.childElementCount;
        triple("平移 m",o.move,-1e7,1e7,(i,n)=>update("move",i,n));
        triple("旋转 °",o.rotate,-3600,3600,(i,n)=>update("rotate",i,n));
        const input=numeric(o.scale,.000001,100000,n=>update("scale",0,n));
        field("统一缩放",input);
        const presets=controls();
        action(presets,"毫米 → 米",()=>update("scale",0,.001));
        action(presets,"恢复变换",()=>change((next,list)=>{
          for (const p of all ? [A.sourceOf(next,list[0])] : list) Object.assign(p,A.pose());
        }));
        while (target.childElementCount>start) panel.append(target.children[start]);
      }
      field("变换范围",scope,()=>{ sourceScope=scope.value==="source" ? source.key : null; position(); });
      target.append(panel);
      position();
      if (sourceSelected) {
        note(source.filename+" · "+row.obj.name);
        action(controls(),"重新导入这份模型",()=>{
          replacing=source.key;
          $("file").click();
        },"primary");
      }
    }

    function addSolid(kind,fit) {
      change(next=>{
        const key=A.token();
        const shape={...A.pose(),key,solid:kind,type:["tank","engine","rcs","turret"].includes(kind) ? kind : "other",
          group:"",name:A.solids[kind],role:fit ? "envelope" : "visual",size:[1,1,kind==="tank" ? 2 : 1]};
        if (fit) {
          shape.move=fit.center;
          shape.size=fit.size.map(v=>Math.max(v,.0001));
        } else if (active()) {
          const {center,high}=scene.rows.get(active()).bounds;
          shape.move=[center[0],center[1],high[2]+shape.size[2]/2];
        }
        if (kind==="turret") {
          shape.size=[1.5,1.5,3];
          shape.joint={parent:active()?.key || "",axis:[0,1,0],pivot:[0,0,0],...J.settings()};
          if (active()) shape.move=J.top(scene.rows.get(active()));
        }
        next.items.push(shape);
        return [key];
      },"已添加，可修改用途、尺寸或安装位置。");
    }
    options($("shape"),A.solids);
    $("add").onclick=()=>addSolid($("shape").value);
    async function load(file,replace) {
      if (!file || busy) return;
      busy=true;
      modal.classList.add("busy");
      const projectFile=/\.shipdesign$/i.test(file.name);
      status("正在读取 "+file.name+" …");
      modal.querySelectorAll(".cad-body,.cad-head").forEach(el=>el.inert=true);
      try {
        check(file.size<=(projectFile ? 140*1024*1024 : Shipyard.exchange.maxSize),"模型上限 64 MiB，工程上限 140 MiB。");
        const bytes=new Uint8Array(await file.arrayBuffer());
        if (projectFile) {
          check(!replace,"请选择用于重新导入的模型文件。");
          const next=await A.open(bytes);
          commit(next,[],"已载入工程 "+file.name,true);
          saved=project;
        } else {
          const old=project.sources.find(s=>s.key===replace);
          const requested=old?.split || $("split").value;
          const data=await A.decode(file.name,bytes,requested);
          const split=data.combat ? "object" : requested;
          const source={...A.pose(),key:A.token(),...old,filename:file.name,split,data};
          const plan=old ? A.reconcile(project,source,old.data,data) : {items:A.makeItems(source,data)};
          if (old && !confirm(plan.summary+"。应用重导入结果？未匹配的旧标注将留在「待重新关联」。")) {
            status("已保留原模型。"); return;
          }
          change(next=>{
            if (!old) A.importPerformance(next,data,plan.items);
            if (old) {
              next.items=next.items.filter(p=>p.source!==old.key);
              next.sources=next.sources.filter(s=>s.key!==old.key);
              next.unmatched.push(...plan.pending);
            }
            next.sources.push(source);
            next.items.push(...plan.items);
            const live=new Set(next.items.map(p=>p.key));
            for (const p of next.items) if (p.joint && !live.has(p.joint.parent)) p.joint.parent="";
            return [plan.items[0].key];
          },plan.summary || "已导入 "+plan.items.length+" 个对象 · "+(data.combat ?
            "按对象保留部件性能。可在「血量与激光」中核对。" : "分类为建议，可在右侧修改。"),true);
        }
      } catch (e) {
        status("未导入，原设计已保留。"+(e instanceof SyntaxError || e instanceof TypeError || e instanceof RangeError ?
          "请检查文件结构、数据范围和格式。" : e.message),true);
      } finally {
        busy=false;
        modal.querySelectorAll(".cad-body,.cad-head").forEach(el=>el.inert=false);
        modal.classList.remove("busy");
      }
    }
    $("import").onclick=$("start").onclick=()=>{replacing=null; $("file").click();};
    $("file").onchange=()=>{
      load($("file").files[0],replacing);
      replacing=null;
      $("file").value="";
    };
    $("attach").onclick=()=>attempt(()=>{
      const ship=currentShip(), mesh=Shipyard.build(ship.design);
      const raw=encoder.encode(JSON.stringify(Shipyard.documentFor(ship,mesh)));
      load(new File([raw],ship.id+".json"));
    });
    $("new").onclick=()=>commit(A.newProject(),[],"已新建空装配，可撤销。",true);
    $("performance").onclick=()=>attempt(()=>{
      view.rest();
      const items=project.items.filter(A.visible);
      const mesh=items.length ? A.renderModel(scene,items) : null;
      const groups=new Map();
      for (const p of project.items) {
        if (p.type!=="tank" || !["visual","structure","volume","envelope"].includes(p.role)) continue;
        const id=p.group||p.key;
        if (!groups.has(id)) groups.set(id,[]);
        for (const b of scene.rows.get(p).batches) groups.get(id).push(b);
      }
      const tankCenters=mesh ? [...groups].map(([id,batches])=>({
        id,center:J.sub(Shipyard.exchange.bounds(batches).center,mesh.center),
      })) : [];
      const focus=selection().map(p=>p.group || p.key);
      Shipyard.performance.open({owner:project,models:A.models(project.items),focus,dims:mesh?.dimensions,download,tankCenters,apply:(data,combat)=>{
        change(next=>{next.hardware=data; next.combat=combat;},Shipyard.performance.summary(data));
      }});
    });
    $("return").onclick=()=>modal.close();
    $("save").onclick=()=>attempt(()=>{
      download(A.save(project),project.id+".shipdesign");
      saved=project;
      status("已请求保存工程，包含原始模型、变换和部件标注。");
    });
    $("export").onclick=()=>attempt(()=>{
      const files=A.gameFiles(project,scene);
      download(Shipyard.pack(project.id,files),project.id+".zip");
      status("已导出船型与当前性能。请另存工程以便再次编辑。");
    });
    modal.addEventListener("cancel",e=>{
      if (busy || mating) e.preventDefault();
      if (mating) mate();
    });
    modal.addEventListener("keydown",e=>{
      if (e.isComposing || busy || Shipyard.sectionEditor.active()) return;
      if ((e.ctrlKey || e.metaKey) && e.key.toLowerCase()==="s") {
        e.preventDefault(); e.target.blur(); $("save").click(); return;
      }
      if (e.target.matches("input,select")) return;
      if (e.ctrlKey || e.metaKey) {
        if (["z","y"].includes(e.key.toLowerCase())) {
          e.preventDefault(); $(e.shiftKey || e.key.toLowerCase()==="y" ? "redo" : "undo").click();
        }
      } else if (e.key.toLowerCase()==="h") $(e.altKey ? "all" : "hide").click();
      else if (e.key.toLowerCase()==="f") view.fit();
    });
    showState(project,scene,[]);
    status("文件只在本机处理。可按对象、面组或连通区域导入。");
    return {
      active:()=>modal.open,
      dirty:()=>project!==saved,
      show(file) {
        if (!modal.open) modal.showModal();
        if (file) load(file);
      },
    };
  }
  Shipyard.studio=studio;
})();
