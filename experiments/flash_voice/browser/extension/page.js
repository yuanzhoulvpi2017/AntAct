// Only injected into a tab the extension created. Runs in Chrome's isolated world.
(() => {
  if (globalThis.antactPage) return;
  const {snapshot, target, sensitive} = globalThis.antactDOM;
  const refs = new Map();
  let prepared, visual;

  function inspect(prefix) {
    refs.clear();
    prepared = null;
    visual = globalThis.antactDOM.visual(globalThis.antactDOM);
    const {nodes, controls, text} = snapshot();
    const visible = [];
    for (const [index, node] of nodes.entries()) {
      if (sensitive(node)) continue;
      const item = controls[index];
      const ref = prefix + index;
      refs.set(ref, {node, label: item.label, url: location.href});
      visible.push({...item, ref});
    }
    return {title: document.title.slice(0, 160), url: location.origin, text, controls: visible};
  }

  function submit(node) {
    // Native HTML forms work with requestSubmit. JS search widgets can consume
    // keydown instead. No system-wide keystroke or focus switch is involved.
    const form = node.form;
    let submitted = false;
    const mark = () => { submitted = true; };
    form?.addEventListener("submit", mark, {capture: true, once: true});
    try {
      const ok = key(node, "Enter");
      if (ok && !submitted && node.isConnected && form === node.form) {
        if (node.matches("button,a[href],input[type=submit]")) node.click();
        else if (form) form.requestSubmit();
      }
    } finally {
      form?.removeEventListener("submit", mark, true);
    }
  }

  function key(node, keyName) {
    const init = {key: keyName === "Space" ? " " : keyName, code: keyName,
                  bubbles: true, cancelable: true, composed: true};
    const accepted = node.dispatchEvent(new KeyboardEvent("keydown", init));
    node.dispatchEvent(new KeyboardEvent("keyup", init));
    return accepted;
  }

  globalThis.antactPage = ({op, name, args, ticket, prefix}) => {
    if (op === "snapshot") return inspect(prefix);
    if (op === "visual") {
      if (!visual) return {error:"请先读取当前网页。"};
      return visual(name, args, refs.get(args.ref));
    }
    visual = null;
    if (name === "history") {
      history.go(args.direction === "back" ? -1 : 1);
      return {};
    }
    if (name === "scroll") {
      window.scrollBy(0, (args.direction === "down" ? 1 : -1) * innerHeight * .85);
      return {};
    }
    const entry = refs.get(args.ref);
    if (!entry || entry.url !== location.href || sensitive(entry.node)) {
      return {error: "页面或控件已变化，请重新读取。"};
    }
    const {node, label} = entry;
    const enter = name === "press" ? args.key === "Enter" : name === "fill" && args.enter === true;
    const current = target(node, enter);
    const control = JSON.stringify([args.ref, name, args.key, enter, current]);
    if (current.label !== label || node.disabled || !node.checkVisibility({visibilityProperty:true,opacityProperty:true})) {
      return {error: "控件已变化，请重新读取。"};
    }
    if (op === "prepare") {
      if (name === "click" && args.try_visual && typeof node.click !== "function") {
        visual = globalThis.antactDOM.visual(globalThis.antactDOM);
        return {ok:false, unclicked:true, label, error:"控件无法直接点击，尚未点击。"};
      }
      prepared = {control, ticket};
      return {hostname: location.hostname, label, submit: current.submit, ticket};
    }
    if (!prepared || prepared.ticket !== ticket || prepared.control !== control) {
      return {error: "确认已失效，请重新读取。"};
    }
    prepared = null;
    refs.clear();
    if (name === "click" || (enter && node.matches("a[href]"))) {
      const anchor = node.closest("a[href]");
      if (anchor) {
        if (anchor.hasAttribute("download") || !["https:", "http:"].includes(anchor.protocol))
          return {error: "不支持下载或外部应用链接。"};
        if (anchor.target && anchor.target !== "_self") return {link: anchor.href};
      }
      node.click();
    } else if (name === "fill") {
      const proto = node instanceof HTMLInputElement ? HTMLInputElement.prototype :
        node instanceof HTMLTextAreaElement ? HTMLTextAreaElement.prototype : null;
      if (!proto && !node.isContentEditable) return {error: "控件不可填写。"};
      node.focus({preventScroll:true});
      if (sensitive(node) || location.href !== entry.url) return {error: "控件已变化。"};
      if (proto) Object.getOwnPropertyDescriptor(proto, "value").set.call(node, args.text);
      else node.textContent = args.text;
      node.dispatchEvent(new Event("input", {bubbles:true}));
      node.dispatchEvent(new Event("change", {bubbles:true}));
      if (enter) {
        if (sensitive(node) || entry.url !== location.href ||
            JSON.stringify(current) !== JSON.stringify(target(node, true))) {
          return {error:"填入后页面变化，未提交。请重新读取。"};
        }
        submit(node);
      }
    } else if (name === "press") {
      if (enter) submit(node);
      else if (args.key === "Space" && node.matches("button,input[type=checkbox]")) node.click();
      else key(node, args.key);
    } else return {error:"未知请求。"};
    return {};
  };
})();
