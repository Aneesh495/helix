import assert from "node:assert/strict";
import fs from "node:fs";
import {chromium} from "playwright";
const base=process.argv[2]||"http://127.0.0.1:8033/";
const expected=JSON.parse(fs.readFileSync("build-counter/cases.json","utf8"));
const net=v=>v[0]-v[1]+v[2]-v[3];
assert.equal(expected.length,81);
for(const [l,r,j,lv,rv,jv] of expected){
  assert.deepEqual(j,l.map((v,i)=>Math.max(v,r[i])));
  assert.deepEqual([lv,rv,jv],[net(l),net(r),net(j)]);
}
const setReceipt=JSON.parse(fs.readFileSync("build-counter/set-cases.json","utf8"));
const [setSource,setCases]=setReceipt;
assert.match(setSource,/^[a-f0-9]{40}$/);
assert.equal(setCases.length,8);
const sorted=xs=>[...xs].sort();
function literal(initial,ops,node){
  const live=new Map(),seen=new Set();
  let base=0,counter=0;
  for(const e of initial){const dot="seed:"+(++base);live.set(e,new Set([dot]));seen.add(dot)}
  for(const op of ops){
    const e=op.slice(1);
    if(op[0]==="+"){const dot=node+":"+(++counter);live.set(e,new Set([dot]));seen.add(dot)}
    else live.delete(e);
  }
  return {live,seen};
}
function literalJoin(left,right){
  const live=new Map();
  for(const e of new Set([...left.live.keys(),...right.live.keys()])){
    const l=left.live.get(e)||new Set(),r=right.live.get(e)||new Set(),dots=new Set();
    for(const d of l)if(r.has(d)||!right.seen.has(d))dots.add(d);
    for(const d of r)if(l.has(d)||!left.seen.has(d))dots.add(d);
    if(dots.size)live.set(e,dots);
  }
  return {live};
}
function receiptDots(state){
  return sorted(state.live.keys()).map(e=>[e,sorted(state.live.get(e)).map(dot=>{
    const [node,count]=dot.split(":");return [node,Number(count)];
  })]);
}
for(const [id,label,initial,lo,ro,lv,rv,jv,ld,rd,jd] of setCases){
  const left=literal(initial,lo,"a"),right=literal(initial,ro,"b"),joined=literalJoin(left,right);
  assert.deepEqual([lv,rv,jv],[left,right,joined].map(state=>sorted(state.live.keys())));
  assert.deepEqual([ld,rd,jd],[left,right,joined].map(receiptDots));
}
const human=xs=>xs.length?xs.join(", "):"Empty";
const printDots=xs=>xs?.length?xs.map(([n,c])=>n+":"+c).join(", "):"(none)";

const browser=await chromium.launch({headless:true});
for(const viewport of [{width:1280,height:800},{width:360,height:780}]){
  const page=await browser.newPage({viewport});
  const errors=[];page.on("pageerror",e=>errors.push(e.message));
  await page.goto(base);
  await page.getByText("Example 1 of 81 · native receipt",{exact:true}).waitFor();
  assert.equal(await page.locator("#case option").count(),81);
  assert(await page.locator("#case").isVisible());
  assert.deepEqual(await (await page.request.get(new URL("cases.json",base).href)).json(),expected);
  for(const i of [0,17,40,80]){
    await page.locator("#case").selectOption({value:String(i)});
    await page.getByText(`Example ${i+1} of 81 · native receipt`,{exact:true}).waitFor();
    assert.deepEqual(await page.locator("#cards strong").allTextContents(),expected[i].slice(3).map(String));
    for(let k=0;k<4;k++)assert.deepEqual(await page.locator("#rows tr").nth(k).locator("td").allTextContents(),expected[i].slice(0,3).map(v=>String(v[k])));
  }
  assert(await page.locator("#next").isDisabled());
  await page.getByRole("button",{name:"Reset",exact:true}).click();
  await page.getByText("Example 1 of 81 · native receipt",{exact:true}).waitFor();
  assert.equal(await page.locator("#case").inputValue(),"0");
  assert(await page.locator("#previous").isDisabled());
  await page.getByRole("button",{name:"Next",exact:true}).click();
  await page.getByText("Example 2 of 81 · native receipt",{exact:true}).waitFor();
  assert.equal(await page.locator("#case").inputValue(),"1");
  assert(await page.evaluate(()=>document.documentElement.scrollWidth<=innerWidth));
  await page.waitForFunction(()=>!document.getElementById("set-case").disabled);
  assert.deepEqual(await (await page.request.get(new URL("set-cases.json",base).href)).json(),setReceipt);
  assert.equal(await page.locator("#set-case option").count(),8);
  for(let i=0;i<setCases.length;i++){
    const [id,label,initial,lo,ro,lv,rv,jv,ld,rd,jd]=setCases[i];
    await page.locator("#set-case").selectOption(String(i));
    await page.getByText(`Set example ${i+1} of 8 · native source ${setSource.slice(0,12)}`,{exact:true}).waitFor();
    assert.deepEqual(await page.locator("#set-cards strong").allTextContents(),[lv,rv,jv].map(human));
    const maps=[ld,rd,jd].map(rows=>new Map(rows));
    const keys=sorted(new Set([...initial,...lv,...rv,...jv,...lo.map(s=>s.slice(1)),...ro.map(s=>s.slice(1))]));
    assert.equal(await page.locator("#set-rows tr").count(),keys.length);
    for(let k=0;k<keys.length;k++){
      const tr=page.locator("#set-rows tr").nth(k);
      assert.equal(await tr.locator("th").textContent(),keys[k]);
      assert.deepEqual(await tr.locator("td").allTextContents(),maps.map(m=>printDots(m.get(keys[k]))));
    }
    assert(await page.evaluate(()=>document.documentElement.scrollWidth<=innerWidth));
  }
  assert(await page.locator("#set-next").isDisabled());
  await page.locator("#set-reset").click();
  assert.equal(await page.locator("#set-case").inputValue(),"0");
  assert(await page.locator("#set-previous").isDisabled());
  await page.locator("#set-next").click();
  assert.equal(await page.locator("#set-case").inputValue(),"1");
  assert.deepEqual(errors,[]);
  await page.close();
  const missing=await browser.newPage({viewport});
  await missing.route("**/set-cases.json",route=>route.fulfill({status:503}));
  await missing.goto(base);
  await missing.getByText("Native set receipts unavailable. Reload to retry.",{exact:true}).waitFor();
  assert(await missing.locator("#set-case").isDisabled());
  assert.equal(await missing.locator("#set-cards .card").count(),0);
  await missing.close();
}
await browser.close();
console.log("81 native integer cases checked independently; 8 native local set histories independently checked; exact public receipts and desktop/mobile selection, reset, table and unavailable controls verified.");
