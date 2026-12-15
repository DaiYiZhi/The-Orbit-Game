(() => {
  "use strict";
  const H=Shipyard.hardware, C=Shipyard.combat;
  const $=id=>document.getElementById(id);
  const fmt=value=>value==null ? "—" : Number(value.toPrecision(7)).toLocaleString("zh-CN",{maximumSignificantDigits:7});
  const summary=data=>{
    const v=H.sample(data);
    return "初装 "+fmt(v.total)+" kg　·　Δv "+fmt(v.dv)+" m/s　·　"+fmt(v.accel)+" m/s²";
  };
  const element=(tag,text,cls)=>{
    const el=document.createElement(tag);
    if (text!==undefined) el.textContent=text;
    if (cls) el.className=cls;
    return el;
  };
  const names={
    dry:["空船质量","kg"],fuel:["推进剂总量","kg"],dv:["理想 Δv","m/s"],isp:["比冲","s"],
    thrust:["整船推力","N"],accel:["初始加速度","m/s²"],duration:["满推时间","s"],flow:["质量流率","kg/s"],
    burnThrust:["整船推力","N"],flowThrust:["整船推力","N"],
  };
  const equations={
    dv:["计算 Δv",["dry","fuel","isp"],"Δv = g₀ Isp × ln(1 + 推进剂 / 空船质量)"],
    fuel:["反算推进剂",["dry","dv","isp"],"推进剂 = 空船质量 × (e^(Δv / g₀ Isp) − 1)"],
    dry:["反算空船质量",["fuel","dv","isp"],"空船质量 = 推进剂 / (e^(Δv / g₀ Isp) − 1)"],
    isp:["反算比冲",["dry","fuel","dv"],"Isp = Δv / (g₀ × ln(1 + 推进剂 / 空船质量))"],
    thrust:["按加速度求推力",["dry","fuel","accel"],"整船推力 = 初始加速度 × 初装总质量"],
    accel:["计算加速度",["dry","fuel","thrust"],"初始加速度 = 整船推力 / 初装总质量"],
    duration:["计算满推时间",["fuel","isp","thrust"],"满推时间 = 推进剂 × g₀ Isp / 整船推力"],
    burnThrust:["按时间求推力",["fuel","isp","duration"],"整船推力 = 推进剂 × g₀ Isp / 满推时间"],
    flow:["计算耗流",["thrust","isp"],"质量流率 = 整船推力 / (g₀ Isp)"],
    flowThrust:["按耗流求推力",["flow","isp"],"整船推力 = 质量流率 × g₀ Isp"],
  };

  function open({owner,models,focus=[],dims,apply,download,tankCenters=[]}) {
    const modal=$("performance");
    const selected=new Set(focus.filter(key=>models.has(key)).map(key=>"part."+key));
    let draft,tanks,drive,control,driveID,controlID,engineOn,controlOn,original;
    let profile,combatOn,originalModels,search="",filter="all",limit=24;
    let mode="dv", page="mass", trial={}, calculated;
    $("perf-name").textContent=owner.name;
    $("perf-copy").hidden=true;
    $("perf-fuel").value=100;
    $("calc-expand").checked=false;
    function setDraft(input) {
      draft=H.normalize(input);
      const d=H.find(draft,"main_engine.v1"), c=H.find(draft,"torque.v1");
      engineOn=!!d; controlOn=!!c;
      driveID=d?.[0] ?? (c?.[0]==="drive" ? "main_engine" : "drive");
      controlID=c?.[0] ?? (d?.[0]==="control" ? "attitude" : "control");
      drive=d?.[1] ?? H.defaults().systems.drive;
      control=c?.[1] ?? H.defaults().systems.control;
      const health=new Map(tanks?.map(t=>[t.id,t.health]));
      tanks=Object.entries(draft.mass.tanks).map(([id,t])=>({id,...t,health:health.get(id)}));
    }
    function hardware() {
      const systems={};
      if (engineOn) systems[driveID]={...drive,feed_order:tanks.map(t=>t.id)};
      if (controlOn) systems[controlID]=control;
      return {mass:{...draft.mass,tanks:Object.fromEntries(tanks.map(({id,health,...t})=>[id,t]))},systems};
    }
    function current(size) {
      if (tanks.some(t=>!H.validID(t.id)) || new Set(tanks.map(t=>t.id)).size!==tanks.length)
        throw new Error("油箱编号不可重复，以小写字母开头，可以包含数字、- 和 _。");
      return H.normalize(hardware(),size);
    }
    function setCombat(data) {
      combatOn=!!data;
      profile=data ? structuredClone(data) : C.defaults();
      if (!data) profile.parts.hull={max_hp:100,threshold:0};
      // Keep health on the draft row through feed-order changes and ID swaps.
      for (const t of tanks) {
        t.health=profile.parts["tank."+t.id];
        delete profile.parts["tank."+t.id];
      }
      filter="all"; search=""; limit=24;
    }
    function currentCombat() {
      if (!combatOn) return;
      const result=structuredClone(profile);
      for (const t of tanks) if (t.health) result.parts["tank."+t.id]={...t.health};
      if (!engineOn) delete result.parts["system."+driveID];
      if (!controlOn) delete result.parts["system."+controlID];
      return result;
    }
    function copyDocument() {
      const data=current(original.hull.dimensions_m);
      return C.write({...original,...data},currentCombat(),originalModels);
    }
    function message(text,error=false) {
      $("perf-status").textContent=text;
      $("perf-status").classList.toggle("error",error);
    }
    function refresh(note="") {
      const pct=Number($("perf-fuel").value);
      $("perf-fuel").style.setProperty("--amount",pct+"%");
      $("perf-percent").textContent="余量 "+pct+"%";
      const area=$("perf-results");
      area.replaceChildren();
      const combatSummary=$("combat-summary");
      combatSummary.hidden=true;
      $("perf-apply").disabled=true;
      $("perf-copy").disabled=true;
      let data;
      try {
        data=current();
        const s=H.sample(data,pct/100);
        const row=(name,value,unit,main=false)=>{
          const box=element("div",undefined,main ? "hero" : "");
          const v=element("strong",Array.isArray(value) ? value.map(fmt).join(" / ") : fmt(value));
          if (value!==null) v.append(element("small"," "+unit));
          box.append(element("span",name),v);
          area.append(box);
        };
        row("剩余理想 Δv",s.dv,"m/s",true);
        row("当前总质量",s.total,"kg");
        row("剩余推进剂",s.fuel,"kg");
        row("油箱总容量",s.capacity,"kg");
        row("满推加速度",s.accel,"m/s²");
        row("质量流率",s.flow,"kg/s");
        row("满推时间",s.duration,"s");
        if (s.turn90) {
          const table=element("table",undefined,"turn-preview");
          const head=table.createTHead().insertRow();
          for (const label of ["转轴","上限 °/s","加速度 °/s²","转 90° 停稳"]) head.append(element("th",label));
          const body=table.createTBody();
          ["俯仰 X","偏航 Y","滚转 Z"].forEach((label,i)=>{
            const r=body.insertRow();
            const short=n=>Number(n.toPrecision(4)).toString();
            for (const text of [label,short(control.max_rate_deg_s[i]),short(s.angularAcceleration[i]*180/Math.PI),
              short(s.turn90[i])+" s"]) r.insertCell().textContent=text;
          });
          area.append(table);
        } else row("姿态控制",null,"");
        row("质心 XYZ",s.center,"m");
        row("转动惯量 XYZ",s.inertia,"kg·m²");
        if (original) {
          try { copyDocument(); $("perf-copy").disabled=false; $("perf-copy").title=""; }
          catch (e) { $("perf-copy").title=e.message; }
        }
        current(dims);
        const combat=currentCombat();
        if (combat) {
          const config=C.compile(combat,C.catalog(data,models));
          combatSummary.hidden=false;
          const active=Object.values(combat.turrets).filter(t=>t.enabled).length;
          combatSummary.replaceChildren(element("strong",config.parts.hull ? "船体 "+fmt(config.parts.hull.max_hp)+" HP" : "船体未设血量"),
            element("span",Object.keys(config.parts).length+" 个部件有血量"),
            element("span",(combat.legacyStrength!==undefined ? "旧版整船" : active+" 座炮塔启用")+"　·　激光强度合计 "+fmt(config.laser?.strength)));
        }
        $("perf-apply").disabled=false;
        message(note || (combat?.legacyStrength!==undefined ?
          "新版游戏只读取炮塔激光。请在「血量与激光」中转移旧版数据。" :
          "应用后随设计保存。更改外观不会重算硬件。"));
      } catch (error) {
        if (!data) area.append(element("p","补全参数后即可查看实时预览。"));
        message(error.message+(original && !$("perf-copy").disabled ? " 可另存原船型副本。" : ""),true);
      }
    }
    function input(parent,label,obj,key,unit,opts={}) {
      const wrap=element("label",label);
      const field=element("input");
      field.type=opts.text ? "text" : "number";
      if (!opts.text) field.step="any";
      else field.maxLength=63;
      field.value=Number.isNaN(obj[key]) ? "" : obj[key];
      field.ariaLabel=opts.aria || label;
      const box=element("span");
      box.append(field);
      if (unit) box.append(element("small",unit));
      wrap.append(box);
      parent.append(wrap);
      field.oninput=()=>{
        obj[key]=opts.text ? field.value : field.valueAsNumber;
        if (opts.onChange) opts.onChange();
        else refresh();
      };
      return field;
    }
    function group(parent,cls="perf-fields") {
      const g=element("div",undefined,cls);
      parent.append(g);
      return g;
    }
    function triple(parent,title,values,unit) {
      parent.append(element("p",title+" · "+unit));
      const row=group(parent,"perf-vector");
      ["X","Y","Z"].forEach((axis,i)=>input(row,axis,values,i,"",{aria:title+" "+axis}));
    }
    function button(parent,title,handler,disabled=false) {
      const b=element("button",title);
      b.type="button";
      b.onclick=handler;
      b.disabled=disabled;
      parent.append(b);
      return b;
    }
    function switcher(parent,title,enabled,onchange,aria) {
      const label=element("label",title,"perf-switch");
      const toggle=element("input");
      toggle.type="checkbox"; toggle.checked=enabled;
      if (aria) toggle.ariaLabel=aria;
      toggle.onchange=()=>{onchange(toggle.checked); draw();};
      label.prepend(toggle);
      parent.append(label);
    }
    function massPage() {
      const root=$("perf-mass"), m=draft.mass;
      root.replaceChildren();
      input(root,"空船质量",m,"dry_mass_kg","kg");
      const extra=element("details");
      extra.append(element("summary","空船质心与转动惯量"));
      triple(extra,"空船质心",m.dry_com_m,"m");
      triple(extra,"空船惯量",m.dry_inertia_kg_m2,"kg·m²");
      root.append(extra);
      const header=group(root,"perf-line");
      header.append(element("h2","分舱与供油顺序"));
      if (tankCenters.length) button(header,"从模型分舱 · "+tankCenters.length,()=>{
        try {
          const data=current(), s=H.sample(data);
          const n=tankCenters.length;
          const next=tankCenters.map(({id,center},i)=>({
            id,center_m:center.slice(),capacity_kg:(s.capacity || 1000*n)/n,initial_kg:s.fuel/n,
            inertia_per_kg_m2:tanks[i]?.inertia_per_kg_m2.slice() || [0,0,0],
            health:tanks.find(t=>t.id===id)?.health,
          }));
          if (!confirm("将按模型中的 "+n+" 个油箱重建供油列表，均分当前总容量和初装量，并采用模型中心。仅保留编号相同的油箱血量。是否继续？")) return;
          tanks=next;
          draw();
        } catch (e) { message(e.message,true); }
      });
      button(header,"＋ 添加油箱",()=>{
        let i=1;
        while (tanks.some(t=>t.id==="tank_"+i)) i++;
        tanks.push({id:"tank_"+i,center_m:[0,0,0],capacity_kg:1000,initial_kg:0,inertia_per_kg_m2:[0,0,0]});
        draw();
        root.lastElementChild.scrollIntoView({block:"nearest"});
      });
      root.append(element("p","按列表从上往下供油。舱位相对合拢船体的外廓中心，舰首朝 −Z。"));
      tanks.forEach((t,i)=>{
        const card=group(root,"tank-entry"), head=group(card,"perf-line");
        head.append(element("strong","油箱 "+(i+1)));
        const buttons=group(head,"perf-actions");
        function move(dir) {
          tanks.splice(i,1); tanks.splice(i+dir,0,t); draw();
        }
        button(buttons,"上移",()=>move(-1),i===0);
        button(buttons,"下移",()=>move(1),i+1===tanks.length);
        button(buttons,"删除",()=>{tanks.splice(i,1); draw();});
        const row=group(card,"tank-fields");
        input(row,"编号",t,"id","",{text:true,aria:"油箱 "+(i+1)+" 编号"});
        input(row,"容量",t,"capacity_kg","kg",{aria:"油箱 "+(i+1)+" 容量"});
        input(row,"初装量",t,"initial_kg","kg",{aria:"油箱 "+(i+1)+" 初装量"});
        const details=element("details");
        details.append(element("summary","油箱中心与每千克惯量"));
        triple(details,"油箱 "+(i+1)+" 中心",t.center_m,"m");
        triple(details,"油箱 "+(i+1)+" 单位惯量",t.inertia_per_kg_m2,"m²");
        card.append(details);
      });
    }
    function powerPage() {
      const root=$("perf-power");
      root.replaceChildren();
      switcher(root,"启用等效主机",engineOn,v=>engineOn=v);
      if (engineOn) {
        const row=group(root);
        input(row,"整船推力",drive,"thrust_n","N");
        input(row,"比冲",drive,"isp_s","s");
        root.append(element("p","填全部主发动机的合计推力。外观喷口数量不会重复计入。"));
      }
      switcher(root,"启用姿态控制",controlOn,v=>controlOn=v);
      if (controlOn) {
        triple(root,"姿控力矩",control.max_torque_nm,"N·m");
        triple(root,"角速度上限",control.max_rate_deg_s,"°/s");
        input(root,"姿控延迟",control,"delay_s","s");
        root.append(element("p","X 为俯仰，Y 为偏航，Z 为滚转。角速度上限约束整船转向。局部接头的角度范围在「旋转约束」中单独设置。"));
      }
    }
    function combatPage() {
      const root=$("perf-combat");
      root.replaceChildren();
      const header=group(root,"perf-line combat-header");
      switcher(header,"启用血量与激光",combatOn,value=>combatOn=value);
      if (!combatOn) {
        root.append(element("p","开启后可为船体和各部件设置血量，逐座选择炮塔是否配备激光。关闭并应用会移除这些设置。"));
        return;
      }
      const ids=C.catalog(hardware(),models);
      const entries=new Map(ids);
      if (original) {
        for (const [id,part] of C.catalog(hardware(),originalModels,original.hull.ports))
          if (!entries.has(id)) entries.set(id,part);
      }
      const stores=new Map(tanks.map(t=>["tank."+t.id,t]));
      const getHP=id=>stores.has(id) ? stores.get(id).health : profile.parts[id];
      function setHP(id,value) {
        if (stores.has(id)) stores.get(id).health=value;
        else if (value) profile.parts[id]=value;
        else delete profile.parts[id];
      }
      const turrets=[...entries].filter(([,p])=>p.type==="turret");
      const legacy=profile.legacyStrength!==undefined;
      if (legacy || turrets.length) {
        input(header,"激光半衰距离",profile,"half_distance_m","m");
      }
      if (legacy) {
        const old=group(root,"tank-entry legacy-laser");
        old.append(element("h2","旧版整船激光"));
        const line=group(old,"perf-line");
        input(line,"整船激光强度",profile,"legacyStrength","");
        button(line,"移除整船激光",()=>{ delete profile.legacyStrength; draw(); });
        old.append(element("p","新版游戏只读取炮塔激光。"+(turrets.length ?
          "下方可指定一座炮塔接收整船强度，转移后可逐座编辑。" :
          "给模型添加炮塔后可以转移，原船型副本会保留旧值。")));
      } else {
        root.append(element("p",turrets.length ?
          "血量与激光可分别开启。各炮塔共用半衰距离，强度独立生效。已设血量的炮塔会在 HP 归零后停用。" :
          "当前没有炮塔。可添加炮塔，或在装配中将部件类型设为「炮塔」。"));
      }
      const missing=new Set([
        ...Object.keys(profile.parts).filter(id=>!ids.has(id) && !id.startsWith("system.")),
        ...Object.keys(profile.turrets).filter(id=>ids.get(id)?.type!=="turret"),
      ]);
      if (missing.size) {
        const notice=group(root,"combat-notice");
        notice.append(element("p",missing.size+" 个部件在当前船上不可用。可转移到当前模型的空闲部件，或清除不匹配的配置。"));
        const candidates=[...missing].filter(id=>id.startsWith("part.") && !ids.has(id));
        if (candidates.length) {
          const line=group(notice,"combat-transfer"), source=element("select"), dest=element("select");
          source.ariaLabel="原船部件"; dest.ariaLabel="当前模型部件";
          for (const id of candidates) source.add(new Option((entries.get(id)?.name || "待关联")+" · "+id,id));
          line.append(source,dest);
          const move=button(line,"转移配置",()=>{
            const from=source.value, to=dest.value;
            if (!to) return;
            C.copyPart(profile,from.slice(5),to.slice(5));
            delete profile.parts[from]; delete profile.turrets[from];
            draw();
          });
          source.onchange=()=>{
            dest.replaceChildren();
            for (const [id,p] of ids) {
              if (!id.startsWith("part.") || getHP(id) || profile.turrets[id]) continue;
              if (profile.turrets[source.value] && p.type!=="turret") continue;
              dest.add(new Option(p.name+" · "+id,id));
            }
            move.disabled=!dest.length;
            if (!dest.length) dest.add(new Option("没有可用部件",""));
          };
          source.onchange();
        }
        button(notice,"清除不匹配的配置",()=>{
          for (const id of missing) {
            if (!ids.has(id)) delete profile.parts[id];
            if (ids.get(id)?.type!=="turret") delete profile.turrets[id];
          }
          draw();
        });
      }

      const tools=group(root,"combat-tools"), query=element("input"), select=element("select");
      query.type="search"; query.value=search;
      query.placeholder=query.ariaLabel="搜索部件名称或 ID";
      select.ariaLabel="筛选部件";
      for (const [key,title] of Object.entries({all:"全部部件",turret:"炮塔",model:"模型部件",system:"系统 / 油箱 / 接口",hp:"已有血量"}))
        select.add(new Option(title,key));
      if (selected.size) select.add(new Option("当前选中 · "+selected.size,"selected"));
      select.value=filter;
      tools.append(query,select);
      const bulk=button(tools,"补齐血量",()=>{
        for (const [id] of matches()) if (!getHP(id)) setHP(id,{max_hp:id==="hull" ? 100 : 20,threshold:0});
        draw();
      });
      bulk.title="仅为筛选结果中未启用血量的部件添加默认值，已填数值保持不变";
      const list=group(root,"combat-list");
      // Put the hull and turret controls first. Limit DOM work on large CAD files.
      const order=new Map([["hull",ids.get("hull")],...turrets,...entries]);
      function matches() {
        const q=search.trim().toLowerCase();
        return [...order].filter(([id,p])=>
          (filter==="all" || filter==="turret" && p.type==="turret" ||
           filter==="model" && id.startsWith("part.") || filter==="system" && /^(tank|system|port)\./.test(id) ||
           filter==="selected" && selected.has(id) || filter==="hp" && getHP(id)) && (p.name+" "+id).toLowerCase().includes(q));
      }
      function rows() {
        list.replaceChildren();
        const filtered=matches();
        const n=filtered.filter(([id])=>!getHP(id)).length;
        bulk.textContent="补齐血量 · "+n;
        bulk.disabled=!n;
        if (!filtered.length) list.append(element("p","没有符合条件的部件。"));
        for (const [id,p] of filtered.slice(0,limit)) {
          const card=group(list,"combat-part"), hp=getHP(id);
          card.dataset.partId=id;
          const head=group(card,"combat-identity");
          head.append(element("strong",p.name));
          const key=element("small",id);
          key.title=id;
          head.append(key);
          if (selected.has(id)) head.append(element("small","当前选中","combat-badge"));
          if (!ids.has(id)) head.append(element("small","仅原船型","combat-badge"));
          const line=group(card,"combat-values");
          switcher(line,"血量",!!hp,on=>setHP(id,on ? {max_hp:id==="hull" ? 100 : 20,threshold:0} : null),p.name+" 启用血量");
          if (hp) {
            input(line,"血量上限",hp,"max_hp","HP",{aria:p.name+" 血量上限"});
            input(line,"损伤阈值",hp,"threshold","",{aria:p.name+" 损伤阈值"});
          }
          if (p.type!=="turret") continue;
          const laser=group(card,"combat-values laser-values");
          if (legacy) {
            button(laser,"转移到此炮塔",()=>{
              profile.turrets[id]={enabled:true,strength:profile.legacyStrength};
              delete profile.legacyStrength;
              draw();
            });
            continue;
          }
          const t=profile.turrets[id];
          switcher(laser,"激光",!!t?.enabled,on=>{
            profile.turrets[id]={enabled:on,strength:Number.isFinite(t?.strength) && t.strength>=0 ? t.strength : 0};
          },p.name+" 启用激光");
          if (t?.enabled) input(laser,"激光强度",t,"strength","",{aria:p.name+" 激光强度"});
          else if (t) laser.append(element("small","已关闭 · 保留强度 "+fmt(t.strength)));
        }
        if (filtered.length>limit) button(list,"显示更多 · 剩余 "+(filtered.length-limit),()=>{limit+=24; rows();});
      }
      query.oninput=()=>{search=query.value; limit=24; rows();};
      select.onchange=()=>{filter=select.value; limit=24; rows();};
      rows();
    }
    function syncTrial() {
      try {
        const data=current(), s=H.sample(data);
        trial={dry:s.dry,fuel:s.fuel,dv:s.dv??0,isp:drive.isp_s,thrust:drive.thrust_n,
          accel:s.accel??0,duration:s.duration??0,flow:s.flow??0};
      } catch {
        trial={dry:draft.mass.dry_mass_kg,fuel:tanks.reduce((sum,t)=>sum+t.initial_kg,0),
          dv:0,isp:drive.isp_s,thrust:drive.thrust_n,accel:0,duration:0,flow:0};
      }
      $("calc-expand").checked=false;
    }
    function solve() {
      const [,keys,equation]=equations[mode];
      const out=$("calc-answer"), hint=$("calc-hint");
      const values=Object.fromEntries(keys.map(key=>[key,trial[key]]));
      const usesFuel=mode==="fuel" || keys.includes("fuel");
      $("calc-expansion").hidden=!usesFuel;
      $("calc-use").disabled=true;
      calculated=null;
      out.replaceChildren();
      hint.textContent=equation+"。g₀ = 9.80665 m/s²。";
      try {
        const result=H.solve(mode,values);
        const [name,unit]=names[mode];
        const answer=element("strong",fmt(result));
        answer.append(element("small"," "+unit));
        out.append(element("span",name),answer);
        const next=current();
        const proposed={...values,[mode]:result};
        if (proposed.dry!==undefined) next.mass.dry_mass_kg=proposed.dry;
        const d=next.systems[driveID]??{...drive,feed_order:tanks.map(t=>t.id)};
        if (proposed.isp!==undefined) d.isp_s=proposed.isp;
        if (proposed.thrust!==undefined) d.thrust_n=proposed.thrust;
        if (mode==="burnThrust" || mode==="flowThrust") d.thrust_n=result;
        next.systems[driveID]=d;
        let text="写入相关输入和计算结果，启用等效主机。";
        if (usesFuel) {
          const s=H.sample(next);
          if (Math.abs(proposed.fuel-s.fuel)<=Number.EPSILON*8*Math.max(s.fuel,proposed.fuel))
            proposed.fuel=s.fuel;
          if (proposed.fuel>s.capacity) text+=" 容量缺口 "+fmt(proposed.fuel-s.capacity)+" kg。";
          if (proposed.fuel!==s.fuel) {
            text+=" 按现有容量比例分配初装量。";
            if (proposed.fuel>s.capacity && !$("calc-expand").checked) {
              out.append(element("p",text+" 勾选同步扩容后可写入。"));
              return;
            }
            H.loadFuel(next,proposed.fuel,$("calc-expand").checked);
          }
        }
        calculated=H.normalize(next);
        out.append(element("p",text));
        $("calc-use").disabled=false;
      } catch (error) {
        out.append(element("p",error.message));
      }
    }
    function calculator() {
      const modes=$("calc-modes"), fields=$("calc-fields");
      modes.replaceChildren(); fields.replaceChildren();
      for (const [key,[title]] of Object.entries(equations)) {
        const b=button(modes,title,()=>{mode=key; calculator();});
        b.ariaPressed=String(key===mode);
      }
      for (const key of equations[mode][1]) {
        const [label,unit]=names[key];
        const title=key==="dv" ? "目标 Δv" : label;
        input(fields,title,trial,key,unit,{onChange:solve,aria:"计算器 "+title});
      }
      solve();
    }
    $("calc-expand").onchange=solve;
    $("calc-reset").onclick=()=>{syncTrial(); calculator();};
    $("calc-use").onclick=()=>{
      if (!calculated) return;
      setDraft(calculated);
      syncTrial();
      $("perf-fuel").value=100;
      draw();
      refresh("已填入草稿。点「应用到飞船」保存到当前设计。");
    };
    function draw() {
      for (const b of modal.querySelectorAll("[data-page]")) {
        b.ariaPressed=String(b.dataset.page===page);
        $("perf-"+b.dataset.page).hidden=b.dataset.page!==page;
      }
      massPage(); powerPage();
      if (page==="combat") combatPage();
      if (page==="calculator") calculator();
      refresh();
    }
    for (const b of modal.querySelectorAll("[data-page]")) b.onclick=()=>{
      page=b.dataset.page;
      $("perf-pages").parentElement.scrollTop=0;
      if (page==="calculator") syncTrial();
      draw();
    };
    $("perf-fuel").oninput=()=>refresh();
    $("perf-cancel").onclick=$("perf-close").onclick=()=>modal.close();
    modal.onkeydown=e=>{
      if (e.key==="s" && (e.ctrlKey || e.metaKey)) {
        e.preventDefault();
        message("点「应用到飞船」后再保存设计。");
      }
    };
    $("perf-apply").onclick=()=>{
      try {
        apply(current(dims),currentCombat());
        modal.close();
      } catch (e) { message(e.message,true); }
    };
    $("perf-import").onclick=()=>$("perf-file").click();
    $("perf-file").onchange=async()=>{
      const file=$("perf-file").files[0];
      $("perf-file").value="";
      if (!file) return;
      try {
        if (file.size>1048576) throw new Error("船型文件上限 1 MiB。");
        const doc=JSON.parse(await file.text());
        if (!modal.open || $("perf-file").onchange!==loadHandler) return;
        if (doc?.schema!=="the_orbit_game.ship-type.v2" || !doc.hull?.dimensions_m) throw new Error("请选用 v2 船型 JSON。");
        const sourceModels=C.modelsOf(doc);
        const combat=C.read(doc,C.catalog(doc,sourceModels,doc.hull.ports));
        setDraft(doc);
        setCombat(combat);
        originalModels=sourceModels;
        original=doc;
        $("perf-copy").hidden=false;
        page="mass";
        draw();
        if (!$("perf-apply").disabled) message("已读取 "+doc.name+" 的性能，原模型与其他字段可通过「另存原船型副本」保留。");
      } catch (e) { message(e.message,true); }
    };
    const loadHandler=$("perf-file").onchange;
    $("perf-copy").onclick=()=>{
      try {
        const copy=copyDocument();
        download(new Blob([JSON.stringify(copy,null,2)+"\n"],{type:"application/json"}),"ship.json");
        message("已请求下载原船型副本，模型引用和其他字段保留。");
      } catch (e) { message(e.message,true); }
    };
    setDraft(owner.hardware);
    setCombat(owner.combat);
    draw();
    modal.showModal();
  }
  Shipyard.performance={open,summary};
})();
