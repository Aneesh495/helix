const by=id=>document.getElementById(id);
const names=["A positive","A negative","B positive","B negative"];
let cases=[],index=0;
const cell=(tag,value)=>{const e=document.createElement(tag);e.textContent=String(value);return e;};
function show(i){
  if(!Number.isInteger(i)||i<0||i>=cases.length)return;
  index=i;by("case").value=String(i);
  const [l,r,j,lv,rv,jv]=cases[i];
  by("status").textContent=`Example ${i+1} of ${cases.length} · native receipt`;
  by("cards").replaceChildren(...["Left value","Right value","Joined value"].map((label,k)=>{
    const c=document.createElement("div");c.className=k===2?"card join":"card";c.append(cell("span",label),cell("strong",[lv,rv,jv][k]));return c;
  }));
  by("rows").replaceChildren(...names.map((name,k)=>{const tr=document.createElement("tr");const th=cell("th",name);th.scope="row";tr.append(th,cell("td",l[k]),cell("td",r[k]),cell("td",j[k]));return tr;}));
  by("formula").textContent=`(${j[0]} + ${j[2]}) − (${j[1]} + ${j[3]}) = ${jv}`;
  by("previous").disabled=i===0;by("next").disabled=i===cases.length-1;
}
try {
const response=await fetch("./cases.json");
if(!response.ok)throw Error("Native receipts unavailable");
cases=await response.json();
if(!Array.isArray(cases)||!cases.length)throw Error("Missing native receipts");
by("case").replaceChildren(...cases.map((_,i)=>{const e=cell("option",i+1);e.value=String(i);return e;}));
by("case").addEventListener("change",e=>show(Number(e.target.value)));
by("previous").addEventListener("click",()=>show(index-1));
by("next").addEventListener("click",()=>show(index+1));
by("reset").addEventListener("click",()=>show(0));
show(0);
} catch (error) {
  by("status").textContent="Native examples could not load. Reload to try again.";
  for (const id of ["case","previous","next","reset"]) by(id).disabled=true;
  throw error;
}
