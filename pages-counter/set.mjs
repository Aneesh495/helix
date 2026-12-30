const by=id=>document.getElementById(id);
const controls=["set-case","set-previous","set-next","set-reset"];
const element=(tag,text)=>{const el=document.createElement(tag);el.textContent=String(text);return el;};
const values=xs=>xs.length?xs.join(", "):"Empty";
const dots=xs=>xs?.length?xs.map(([node,counter])=>node+":"+counter).join(", "):"(none)";
let cases=[],source="",index=0;
function validate(data){
  if(!Array.isArray(data)||data.length!==2||!/^[a-f0-9]{40}$/.test(data[0])||!Array.isArray(data[1])||!data[1].length)throw Error("Invalid receipt");
  for(const row of data[1])if(!Array.isArray(row)||row.length!==11||typeof row[0]!=="string"||typeof row[1]!=="string"||row.slice(2).some(x=>!Array.isArray(x)))throw Error("Invalid case");
}
function show(i){
  if(!Number.isInteger(i)||i<0||i>=cases.length)return;
  index=i;by("set-case").value=String(i);
  const [id,label,base,lo,ro,lv,rv,jv,ld,rd,jd]=cases[i];
  by("set-status").textContent=`Set example ${i+1} of ${cases.length} · native source ${source.slice(0,12)}`;
  by("set-cards").replaceChildren(...[["Left replica",lv,lo],["Right replica",rv,ro],["Joined set",jv,[]]].map(([name,state,ops],k)=>{
    const card=document.createElement("div");card.className=k===2?"card join":"card";
    card.append(element("span",name),element("strong",values(state)));
    card.append(element("p",k===2?"Either delivery order":ops.length?ops.join(" → "):"No changes"));
    return card;
  }));
  const maps=[ld,rd,jd].map(rows=>new Map(rows));
  const keys=[...new Set([...base,...lv,...rv,...jv,...lo.map(s=>s.slice(1)),...ro.map(s=>s.slice(1))])].sort();
  by("set-rows").replaceChildren(...keys.map(key=>{
    const tr=document.createElement("tr");const th=element("th",key);th.scope="row";
    tr.append(th,...maps.map(m=>element("td",dots(m.get(key)))));return tr;
  }));
  by("set-summary").textContent="Starting set: "+values(base)+" · "+label+" · Joined set: "+values(jv);
  by("set-previous").disabled=i===0;by("set-next").disabled=i===cases.length-1;
}
try{
  const response=await fetch("set-cases.json");if(!response.ok)throw Error("Unavailable");
  const data=await response.json();validate(data);[source,cases]=data;
  by("set-case").replaceChildren(...cases.map((row,i)=>{const option=element("option",row[1]);option.value=String(i);return option;}));
  by("set-case").onchange=()=>show(Number(by("set-case").value));
  by("set-previous").onclick=()=>show(index-1);by("set-next").onclick=()=>show(index+1);by("set-reset").onclick=()=>show(0);
  for(const id of controls)by(id).disabled=false;show(0);
}catch{
  by("set-status").textContent="Native set receipts unavailable. Reload to retry.";
  for(const id of controls)by(id).disabled=true;
}
