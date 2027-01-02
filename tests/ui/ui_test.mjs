// Headless WebKit (the engine inside the Mac app) against mock_app.py. Needs Playwright with its WebKit:
//   PLAYWRIGHT_FROM=<folder whose node_modules has playwright> node tests/ui/ui_test.mjs
import { spawn } from "node:child_process";
import { createRequire } from "node:module";
import assert from "node:assert/strict";
import { fileURLToPath } from "node:url";
import { dirname, join } from "node:path";

const here = dirname(fileURLToPath(import.meta.url));
const { webkit } = createRequire(join(process.env.PLAYWRIGHT_FROM || process.cwd(), "noop.js"))("playwright");
const shots = process.env.SHOTS;   // optional folder for screenshots
let port = 4400;
const procs = []; process.on("exit", () => procs.forEach((p) => p.kill()));
async function app(mode) {
  const p = ++port, proc = spawn("python3", [join(here, "mock_app.py"), String(p), mode], { stdio: "inherit" }); procs.push(proc);
  for (let i = 0; i < 50; i++) { try { await fetch(`http://127.0.0.1:${p}/`); break; } catch { await new Promise((r) => setTimeout(r, 100)); } }
  return { url: `http://127.0.0.1:${p}/`, stop: () => proc.kill() };
}
const browser = await webkit.launch();
async function page(mode, opts = {}) {
  const a = await app(mode), ctx = await browser.newContext({ viewport: { width: 1100, height: 800 }, ...opts }), pg = await ctx.newPage();
  const errors = []; pg.on("pageerror", (e) => errors.push(String(e)));
  await pg.goto(a.url);
  return { pg, errors, done: async () => { await ctx.close(); a.stop(); } };
}
const ok = (name) => console.log("ok  ", name);

{ // normal: swipe with keys, undo, review, apply with progress and stop; dark and light
  for (const scheme of ["dark", "light"]) {
    const { pg, errors, done } = await page("normal", { colorScheme: scheme });
    await pg.waitForSelector("#nm");
    const bg = await pg.evaluate(() => getComputedStyle(document.body).backgroundColor);
    assert.equal(bg, scheme === "dark" ? "rgb(11, 11, 12)" : "rgb(251, 251, 250)", "follows " + scheme + " mode");
    if (shots) await pg.screenshot({ path: `${shots}/card-${scheme}.png` });
    if (scheme === "light") { await done(); ok("light mode"); continue; }
    assert.equal(await pg.textContent("#nm"), "Person 00000");
    assert.equal(await pg.inputValue("#msg"), "Happy holidays, Person!", "{first name} is filled in");
    await pg.keyboard.press("i");
    assert.equal(await pg.evaluate(() => document.activeElement.id), "msg", "i jumps into the message box");
    assert.equal(await pg.inputValue("#msg"), "Happy holidays, Person!", "the i isn't typed");
    await pg.keyboard.press("Escape");
    assert.notEqual(await pg.evaluate(() => document.activeElement.id), "msg", "Esc leaves the box");
    await pg.evaluate(() => appSetDefault("Hey {first name}"));   // what Settings does
    assert.equal(await pg.inputValue("#msg"), "Hey Person", "Settings changes the default live");
    await pg.evaluate(() => appSetDefault("Happy holidays, {first name}!"));
    assert.equal(await pg.getAttribute('a:text("open in Messages")', "href"), "sms:+14085550000", "open in Messages uses the number");
    await pg.keyboard.press("d"); await pg.waitForTimeout(250);
    assert.equal(await pg.textContent("#nm"), "Person 00001");
    await pg.keyboard.press("ArrowRight"); await pg.waitForTimeout(250);
    assert.equal(await pg.textContent("#nm"), "Person 00002");
    await pg.keyboard.press("d"); await pg.waitForTimeout(250);
    await pg.keyboard.press("k"); await pg.waitForTimeout(250);
    assert.match(await pg.textContent("#tally"), /0 text · 1 keep · 2 delete/);
    await pg.evaluate(() => appUndo()); await pg.waitForTimeout(300);   // what Edit › Undo (⌘Z) calls
    assert.match(await pg.textContent("#tally"), /0 text · 0 keep · 2 delete/, "undo removes the last decision");
    await pg.evaluate(() => appFind());   // what Edit › Find (⌘F) calls
    await pg.keyboard.type("00017"); await pg.waitForTimeout(150);
    assert.equal(await pg.textContent("#nm"), "Person 00017", "find jumps to the match");
    await pg.keyboard.type("x"); await pg.waitForTimeout(150);
    assert.match(await pg.textContent("#card"), /No match/);
    await pg.keyboard.press("Escape"); await pg.waitForTimeout(150);
    assert.match(await pg.textContent("#count"), /of 30/, "Escape clears the search");
    await pg.keyboard.press("r");
    await pg.click('[data-t="delete"]');
    assert.equal(await pg.locator("#rows .row").count(), 2);
    assert.equal(await pg.textContent("#delbtn"), "Delete contacts (2)", "recap shows the delete button with the count");
    assert.ok(!(await pg.isDisabled("#sendbtn")), "Send is never disabled");
    assert.deepEqual(await pg.$$eval("#recap .acts button", bs => bs.map(b => b.textContent)), ["Send messages (0)", "Export contacts to delete (2)", "Delete contacts (2)"], "order: send, export with a count, delete; no test button");
    await pg.click("#sendbtn"); await pg.waitForFunction(() => /No texts left/.test(document.querySelector("#dry").textContent));
    assert.ok(await pg.evaluate(() => { const r = document.querySelector("#dry").getBoundingClientRect(), b = document.querySelector("#sendbtn").getBoundingClientRect(); return r.top - b.bottom < 120; }), "the answer shows right under the buttons");
    await pg.click("#expbtn"); await pg.waitForFunction(() => /contacts-to-delete\.csv/.test(document.querySelector("#dry").textContent));
    await pg.click("#delbtn");
    await pg.waitForSelector("#prog", { state: "visible" });
    assert.match(await pg.textContent("#progtext"), /Deleting 1 of 2/, "one progress line with a count");
    assert.ok(!/Person 0000/.test(await pg.textContent("#dry")), "no names while it runs");
    assert.equal(await pg.locator("text=Stop after this one").count(), 0, "no stop control");
    await pg.waitForFunction(() => /^Deleted 2 of 2/.test(document.querySelector("#dry").textContent), null, { timeout: 8000 });
    assert.ok(!(await pg.isVisible("#prog")), "the bar goes away when it's done");
    assert.ok(await pg.getAttribute("#card", "aria-live"), "card is announced to VoiceOver");
    assert.equal(await pg.getAttribute('[data-b="prev"]', "aria-label"), "Previous contact");
    assert.deepEqual(errors, []);
    await done(); ok("dark mode, keys, undo, review, progress bar with a count, no stop control, labels");
  }
}
{ const { pg, errors, done } = await page("small");   // deciding the last contact opens the recap by itself
  await pg.waitForSelector("#nm");
  for (const k of ["k", "d", "Enter"]) { await pg.keyboard.press(k); await pg.waitForTimeout(250); }
  await pg.waitForFunction(() => document.body.classList.contains("rv"), null, { timeout: 3000 });
  assert.ok(await pg.isHidden("#rvnote"), "no helper line on the recap");
  assert.equal(await pg.textContent("#sendbtn"), "Send messages (1)");
  assert.equal(await pg.textContent("#delbtn"), "Delete contacts (1)");
  assert.deepEqual(errors, []); if (shots) await pg.screenshot({ path: `${shots}/recap.png` });
  await done(); ok("recap opens when every contact has a decision"); }
{ const { pg, errors, done } = await page("dups");   // duplicates come first
  await pg.waitForFunction(() => document.body.classList.contains("mg"));
  assert.equal(await pg.textContent("#mtitle"), "Duplicates (2)");
  assert.equal(await pg.textContent("#mergeall"), "Merge all (2)", "every group can be merged");
  assert.ok(!/\b(keep|text|delete)\b/.test(await pg.evaluate(() => document.body.innerText)), "no keep/text/delete anywhere on the merge page");
  assert.equal(await pg.locator("[data-merge]:disabled").count(), 0, "every Merge button is live");
  for (const sel of ["#chips", "#count", "#tally", "#q", "#rvbtn"]) assert.ok(!(await pg.isVisible(sel)), `${sel} is hidden on the merge page`);
  if (shots) await pg.screenshot({ path: `${shots}/merge.png` });
  await pg.click("#mergeall");
  await pg.waitForFunction(() => !document.body.classList.contains("mg"), null, { timeout: 5000 });
  assert.match(await pg.textContent("#count"), /of 4/, "4 cards left after 2 merges");
  assert.match(await pg.textContent("#count"), /1 \/ 4 done/, "the disagreeing group's card is undecided again");
  assert.deepEqual(errors, []); await done(); ok("merge page: no decisions shown, every Merge live, merge all, then the queue"); }
{ const { pg, errors, done } = await page("undelivered");   // texts Messages couldn't deliver have their own tab
  await pg.waitForSelector("#nm"); await pg.keyboard.press("r");
  assert.match(await pg.textContent("#tabs"), /Not delivered 1/); assert.equal(await pg.textContent("#sendbtn"), "Send messages (0)", "not delivered isn't queued again");
  await pg.click('[data-t="undelivered"]');
  assert.match(await pg.textContent("#rows"), /Person 00001[\s\S]*not delivered/);
  assert.equal(await pg.textContent("#retrybtn"), "Resend as SMS (1)");
  await pg.click("#retrybtn"); await pg.waitForFunction(() => /Resent 1 of 1 as SMS/.test(document.querySelector("#dry").textContent));
  assert.doesNotMatch(await pg.textContent("#tabs"), /Not delivered/, "the tab goes away once resent");
  assert.deepEqual(errors, []); if (shots) await pg.screenshot({ path: `${shots}/undelivered.png` });
  await done(); ok("not delivered texts: own tab, Resend as SMS"); }
{ const { pg, errors, done } = await page("nohistory");
  await pg.waitForSelector("#nm");
  assert.equal(await pg.textContent(".banner"), "Turn on message history");
  assert.equal(await pg.locator('.chip[data-f="dead"]').count(), 0, "no fake 'dead' bucket without history");
  assert.equal(await pg.locator(".status .cls").count(), 0);
  assert.deepEqual(errors, []); if (shots) await pg.screenshot({ path: `${shots}/nohistory.png` });
  await done(); ok("no Full Disk Access: banner, no fake dead"); }
{ const { pg, errors, done } = await page("empty");
  await pg.waitForFunction(() => /No contacts/.test(document.body.textContent));
  assert.ok(!(await pg.isVisible("footer")), "no swipe buttons with nothing to swipe");
  assert.deepEqual(errors, []); await done(); ok("empty contacts"); }
{ const { pg, errors, done } = await page("error");
  await pg.waitForFunction(() => /Something went wrong/.test(document.body.textContent));
  assert.match(await pg.textContent("#card"), /test error/);
  assert.deepEqual(errors, []); await done(); ok("error state"); }
{ const t0 = Date.now(), { pg, errors, done } = await page("huge");
  await pg.waitForSelector("#nm"); const load = Date.now() - t0;
  const t1 = Date.now(); for (let i = 0; i < 20; i++) { await pg.keyboard.press("k"); await pg.waitForTimeout(130); }
  const per = (Date.now() - t1) / 20;
  assert.ok(load < 8000, `20k contacts load in ${load} ms`); assert.ok(per < 400, `${per} ms per swipe`);
  assert.match(await pg.textContent("#count"), /of 20000/);
  assert.deepEqual(errors, []); await done(); ok(`20,000 contacts: first card ${load} ms, ${Math.round(per)} ms per swipe`); }
{ const { pg, done } = await page("normal", { deviceScaleFactor: 2 });
  await pg.waitForSelector("#nm");
  await pg.evaluate(() => { document.body.style.zoom = "2"; });   // what View › Zoom In does, at 200%
  const overflow = await pg.evaluate(() => document.querySelector("#card").scrollWidth > document.querySelector("main").clientWidth + 2);
  assert.ok(!overflow, "card fits at 200% zoom"); if (shots) await pg.screenshot({ path: `${shots}/zoom200.png` });
  await done(); ok("200% zoom fits"); }
await browser.close();
process.exit(0);
