// Manifest V3 service worker. Never enumerate the user's windows or tabs.
// Only remember IDs returned by windows.create and tabs.create in this session.
const home = chrome.runtime.getURL("start.html");
const delay = ms => new Promise(resolve => setTimeout(resolve, ms));
let session = null;

function badge(text, title) {
  chrome.action.setBadgeText({text});
  chrome.action.setBadgeBackgroundColor({color: "#375C7C"});
  chrome.action.setTitle({title});
}

function stop(s, error = false) {
  if (session !== s) return;
  session = null;
  s.pending = null;
  s.visual = null;
  s.tabs.clear();
  s.port.disconnect();
  badge(error ? "!" : "", error ? "无法连接，请检查 AntAct 本机组件" : "连接 AntAct 并新建专用窗口");
}

function remember(s, id) {
  const number = ++s.next;
  s.tabs.set(number, id);
  s.current = number;
}

function forget(id) {
  const s = session;
  if (!s) return;
  for (const [n, tabId] of s.tabs) {
    if (tabId !== id) continue;
    if (s.visual?.tabId === id) s.visual = null;
    s.tabs.delete(n);
    if (s.current === n) s.current = [...s.tabs.keys()].pop();
    if (!s.tabs.size) stop(s);
    break;
  }
}
chrome.tabs.onDetached.addListener(forget);
chrome.tabs.onRemoved.addListener(forget);
chrome.windows.onRemoved.addListener(id => {
  const s = session;
  if (s && s.windowId === id) stop(s);
});

function fail(detail) { throw Object.assign(new Error(detail), {name:"AntActError"}); }
function check(s, req) {
  if (s !== session || s.pending !== req) fail("操作已停止。");
}

function allowed(raw) {
  const u = new URL(raw);
  const host = u.hostname.replace(/\.$/, "");
  if (!["https:", "http:"].includes(u.protocol) || u.username || u.password || u.port ||
      !host.includes(".") || /\.(localhost|local|internal|lan|home\.arpa)$/.test(host) ||
      /^(0|10|127|169\.254|192\.168|172\.(1[6-9]|2\d|3[01]))\./.test(host))
    fail("仅支持公开网页。");
  return u.href;
}

async function owned(s, req, n = s.current) {
  check(s, req);
  const id = s.tabs.get(n);
  if (id === undefined) fail("标签不在本次专用窗口内。");
  const tab = await chrome.tabs.get(id);
  check(s, req);
  if (tab.windowId !== s.windowId || s.tabs.get(n) !== id || tab.incognito) {
    forget(id);
    fail("标签已移出专用窗口。");
  }
  return tab;
}

async function create(s, req, url) {
  check(s, req);
  const tab = await chrome.tabs.create({windowId:s.windowId, url:home, active:true});
  if (s === session && tab.windowId === s.windowId) remember(s, tab.id);
  check(s, req);
  if (url !== home) {
    await owned(s, req);
    if (s.tabs.get(s.current) !== tab.id) fail("专用标签已变化。");
    await chrome.tabs.update(tab.id, {url});
  }
}

async function page(s, req, command) {
  const tab = await owned(s, req);
  if (tab.url === home && command.op === "snapshot")
    return {title:"AntAct 专用窗口", url:"about:blank", controls:[]};
  allowed(tab.url);
  const target = {tabId:tab.id};
  await chrome.scripting.executeScript({target, files:["inspect.js", "page.js"]});
  await owned(s, req);
  if (s.tabs.get(s.current) !== tab.id) fail("标签已变化。");
  const [out] = await chrome.scripting.executeScript({
    target, func: payload => globalThis.antactPage(payload), args:[command],
  });
  await owned(s, req);
  if (!out?.result || s.tabs.get(s.current) !== tab.id) fail("页面已变化，请重新读取。");
  if (out.result.error && !out.result.unclicked) fail(out.result.error);
  return out.result;
}

// Only the explicitly enabled extension build has this permission. Attach
// to one managed tab for each short operation, never across model inference
// or a user confirmation. There is no caller-supplied debugger command.
async function withViewport(s, req, tabId, action) {
  if (!chrome.debugger || !chrome.runtime.getManifest().permissions.includes("debugger"))
    fail("请开启看图补点，更新扩展后在 Chrome 重新加载并连接。");
  const source = {tabId};
  async function validate() {
    const tab = await owned(s, req);
    if (tab.id !== tabId || !tab.active || tab.pendingUrl || tab.status !== "complete")
      fail("当前专用标签已变化或还在加载，请重新读取。");
    allowed(tab.url);
  }
  await validate();
  try {
    await chrome.debugger.attach(source, "1.3");
  } catch {
    fail("无法连接专用标签，请检查扩展调试权限或关闭该页开发者工具。");
  }
  try {
    await validate();
    return await action(source, validate);
  } finally {
    await chrome.debugger.detach(source).catch(() => {});
  }
}

async function capture(source, {width,height}) {
  const {data} = await chrome.debugger.sendCommand(source, "Page.captureScreenshot",
    {format:"jpeg",quality:72,captureBeyondViewport:false});
  // Match the CSS viewport even on Retina and at non-default page zoom.
  const blob = new Blob([Uint8Array.from(atob(data), c => c.charCodeAt(0))], {type:"image/jpeg"});
  const image = await createImageBitmap(blob);
  const canvas = new OffscreenCanvas(width, height);
  canvas.getContext("2d", {willReadFrequently:true}).drawImage(image, 0, 0, width, height);
  image.close();
  return canvas;
}

function region(canvas, {x,y}) {
  return canvas.getContext("2d").getImageData(x-48, y-32, 96, 64).data;
}

async function encode(canvas) {
  for (const quality of [.78,.53,.32]) {
    const result = await canvas.convertToBlob({type:"image/jpeg", quality});
    if (result.size > 360000) continue;
    const bytes = new Uint8Array(await result.arrayBuffer());
    let binary = "";
    for (let i=0; i<bytes.length; i+=8192)
      binary += String.fromCharCode(...bytes.subarray(i,i+8192));
    return btoa(binary);
  }
  fail("网页截图过大，请缩小窗口。");
}

async function visualView(s, req, tabId) {
  if (req.args.tab !== undefined && req.args.tab !== s.current) fail("专用标签已切换，停止操作。");
  return withViewport(s, req, tabId, async (source, validate) => {
    const state = await page(s, req, {op:"visual",name:"start",args:req.args});
    await validate();
    // The first compositor frame can still contain fallback glyphs. Let
    // Chrome paint once before taking the image used for exact comparison.
    if (req.args.initial) {
      await chrome.debugger.sendCommand(source, "Page.captureScreenshot",
        {format:"jpeg",quality:30,captureBeyondViewport:false});
      await delay(120);
      await page(s, req, {op:"visual",name:"verify",args:state});
      await validate();
    }
    const canvas = await capture(source, state);
    const jpeg = await encode(canvas);
    await page(s, req, {op:"visual",name:"verify",args:state});
    await validate();
    s.visual = {tabId,state,canvas};
    expireView(s, state.frame);
    return {...state,jpeg,canScroll:true};
  });
}

function expireView(s, frame) {
  setTimeout(() => { if (s.visual?.state.frame === frame) s.visual = null; }, 90000);
}

async function visualInput(s, req, tabId) {
  const view = s.visual;
  const {args,op,ticket} = req;
  if (!view || view.tabId !== tabId || view.state.frame !== args.frame)
    fail("截图已失效，请重新读取。");
  if (op === "run") s.visual = null;
  return withViewport(s, req, tabId, async (source, validate) => {
    if (op === "prepare") {
      const info = await page(s, req, {op:"visual",name:"prepare",args});
      view.ticket = crypto.randomUUID();
      return {...info,ticket:view.ticket};
    }
    const scroll = req.name === "visual_scroll";
    if (scroll) {
      if (!Number.isInteger(args.lines) || !args.lines || Math.abs(args.lines)>8) fail("滚动行数无效。");
      await page(s, req, {op:"visual",name:"prepare",args});
    } else if (op !== "run" || !ticket || ticket !== view.ticket) fail("确认已失效。");
    await page(s, req, {op:"visual",name:"verify",args});
    const before = region(view.canvas, args);
    const after = region(await capture(source, view.state), args);
    if (before.some((value,i) => after[i] !== value)) fail("画面已变化，未补点，请重新读取。");
    await page(s, req, {op:"visual",name:"commit",args});
    await validate();
    if (scroll) {
      await chrome.debugger.sendCommand(source, "Input.dispatchMouseEvent",
        {type:"mouseWheel",x:args.x,y:args.y,deltaX:0,deltaY:args.lines*40});
      return;
    }
    const point = {x:args.x,y:args.y,button:"left",clickCount:1};
    await chrome.debugger.sendCommand(source, "Input.dispatchMouseEvent", {...point,type:"mousePressed"});
    await chrome.debugger.sendCommand(source, "Input.dispatchMouseEvent", {...point,type:"mouseReleased"});
  });
}

async function handle(s, req) {
  const {name, args, op} = req;
  if (name !== "visual_click" && name !== "visual_scroll") s.visual = null;
  if (op === "prepare" && name === "visual_click") {
    return visualInput(s, req, (await owned(s, req)).id);
  }
  if (op === "prepare" && ["click","press","fill"].includes(name)) {
    return page(s, req, {...req, ticket:crypto.randomUUID()});
  }
  if (op !== "run") fail("未知请求。");
  if (name === "tabs" && args.action === "list") {
    const tabs = [];
    for (const n of s.tabs.keys()) {
      const tab = await owned(s, req, n);
      tabs.push({tab:n, title:(tab.title || "").slice(0,100), current:n === s.current});
    }
    return {tabs};
  }
  const tab = await owned(s, req);
  if (name === "visual_view") return visualView(s, req, tab.id);
  if (name === "visual_click" || name === "visual_scroll") {
    await visualInput(s, req, tab.id);
  } else if (name === "open") {
    const url = args.url === "about:blank" ? home : allowed(args.url);
    if (args.new_tab && tab.url !== home) await create(s, req, url);
    else await chrome.tabs.update(tab.id, {url});
  } else if (name === "tabs") {
    const n = args.tab || s.current;
    const target = await owned(s, req, n);
    if (args.action === "close") {
      // Keep the dedicated window alive without touching any other tabs.
      if (s.tabs.size === 1) await create(s, req, home);
      await owned(s, req, n);
      await chrome.tabs.remove(target.id);
      forget(target.id);
    } else if (args.action === "switch") {
      await chrome.tabs.update(target.id, {active:true});
      s.current = n;
    } else fail("未知标签操作。");
  } else if (name === "history") {
    if (!["back", "forward"].includes(args.direction)) fail("未知导航操作。");
    await page(s, req, req);
  } else if (["click","press","fill","scroll"].includes(name)) {
    const result = await page(s, req, req);
    if (result.link) await create(s, req, allowed(result.link));
  } else if (name !== "read") fail("未知请求。");
  await delay(name === "read" ? Math.max(0, Math.min(3000, args.wait_ms || 0)) : 350);
  for (let i = 0; i < 45; i++) {
    const current = await owned(s, req);
    if (current.status === "complete" && !current.pendingUrl) break;
    await delay(200);
  }
  return page(s, req, {op:"snapshot", prefix:crypto.randomUUID().slice(0,6)+"-"});
}

async function fromHost(s, req) {
  if (session !== s) return;
  if (req.ready && !s.windowId) {
    const window = await chrome.windows.create({url:home, type:"normal", focused:false, incognito:false});
    if (session !== s) return;
    s.windowId = window.id;
    remember(s, window.tabs[0].id);
    badge("ON", "AntAct 已连接 · 点此断开");
    return;
  }
  if (req.op === "abort") {
    if (s.pending?.id === req.id) s.pending = null;
    return;
  }
  s.pending = req;
  let result;
  try {
    for (let i=0; i<50 && !s.windowId; i++) await delay(100);
    result = {data:await handle(s, req)};
  } catch (e) {
    // Chrome diagnostics can contain personal URLs. Send only local messages.
    const error = e.name === "AntActError" ? e.message : "无法操作此网页，请重新读取或检查扩展的站点权限。";
    result = {error};
  }
  if (session === s && s.pending === req) {
    s.pending = null;
    s.port.postMessage({id:req.id, ...result});
  }
}

function toggleConnection() {
  if (session) return stop(session);
  const port = chrome.runtime.connectNative("com.antact.voice");
  const s = {port, tabs:new Map(), next:0, current:null, pending:null};
  session = s;
  badge("…", "正在连接 AntAct");
  port.onDisconnect.addListener(() => {
    const unavailable = !!chrome.runtime.lastError;
    stop(s, unavailable || !s.windowId);
  });
  port.onMessage.addListener(req => fromHost(s, req).catch(() => stop(s,true)));
}
chrome.action.onClicked.addListener(toggleConnection);
