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
  await page.getByRole("button",{name:"Reset"}).click();
  await page.getByText("Example 1 of 81 · native receipt",{exact:true}).waitFor();
  assert.equal(await page.locator("#case").inputValue(),"0");
  assert(await page.locator("#previous").isDisabled());
  await page.getByRole("button",{name:"Next"}).click();
  await page.getByText("Example 2 of 81 · native receipt",{exact:true}).waitFor();
  assert.equal(await page.locator("#case").inputValue(),"1");
  assert(await page.evaluate(()=>document.documentElement.scrollWidth<=innerWidth));
  assert.deepEqual(errors,[]);
  await page.close();
}
await browser.close();
console.log("81 native integer cases checked independently; exact public receipts and desktop/mobile selection, reset, and table outputs verified.");
