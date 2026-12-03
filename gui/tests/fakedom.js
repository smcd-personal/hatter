// A small stand-in DOM for loading ui/app.js under node: enough for what the
// page does (build elements, set text and attributes, find its buttons, move
// focus), and nothing it doesn't.
"use strict";

function makeDocument() {
  const listeners = {};
  const document = {
    hidden: false,
    activeElement: null,
    listeners,
    byId: {},
    createElement: tag => new El(tag, document),
    getElementById(id) {
      if (!this.byId[id]) this.byId[id] = new El(id === "tree" ? "main" : "div", document);
      return this.byId[id];
    },
    addEventListener(t, f) { listeners[t] = f; },
  };
  return document;
}

class El {
  constructor(tag, doc) {
    this.tagName = tag.toUpperCase();
    this.doc = doc;
    this.children = [];
    this.parent = null;
    this.className = "";
    this.dataset = {};
    this.attrs = {};
    this.listeners = {};
    this.style = { setProperty() {} };
    this._text = "";
  }
  get classList() {
    const names = () => this.className.split(/\s+/).filter(Boolean);
    const set = l => { this.className = l.join(" "); };
    return {
      contains: c => names().includes(c),
      toggle: (c, on) => {
        const has = names().includes(c);
        if (on === undefined) on = !has;
        if (on && !has) set(names().concat(c));
        if (!on && has) set(names().filter(n => n !== c));
        return on;
      },
      add: c => { if (!names().includes(c)) set(names().concat(c)); },
      remove: c => set(names().filter(n => n !== c)),
    };
  }
  set textContent(v) { this._text = String(v); this.children = []; }
  get textContent() {
    return this._text + this.children.map(c => (typeof c === "string" ? c : c.textContent)).join("");
  }
  append(...xs) { for (const x of xs) { if (typeof x !== "string") x.parent = this; this.children.push(x); } }
  replaceChildren(...xs) { this.children = []; this._text = ""; this.append(...xs); }
  setAttribute(k, v) { this.attrs[k] = String(v); }
  getAttribute(k) { return this.attrs[k]; }
  addEventListener(t, f) { this.listeners[t] = f; }
  // A click bubbles, as in a browser: each element up the tree that listens
  // hears it, with this one as the target.
  click() {
    if (this.disabled) return;
    const ev = { target: this, preventDefault() {} };
    for (let e = this; e; e = e.parent) if (e.listeners.click) e.listeners.click(ev);
  }
  focus() { this.doc.activeElement = this; }
  closest(sel) {
    for (let e = this; e; e = e.parent) if (matches(e, sel)) return e;
    return null;
  }
  // A NodeList, as a browser gives: length, item(), forEach and iteration,
  // but none of an array's other methods. Code that needs indexOf or find
  // must copy it into an array first, as it must in a real page.
  querySelectorAll(sel) {
    const out = [];
    const walk = e => e.children.forEach(c => { if (typeof c !== "string") { if (matches(c, sel)) out.push(c); walk(c); } });
    walk(this);
    return new NodeList(out);
  }
  // Every element below, depth first, as an array.
  all() { return [...this.querySelectorAll("*")]; }
}

class NodeList {
  constructor(items) {
    this.length = items.length;
    items.forEach((x, i) => { this[i] = x; });
    Object.defineProperty(this, "_items", { value: items });
  }
  item(i) { return this._items[i] || null; }
  forEach(f) { this._items.forEach(f); }
  [Symbol.iterator]() { return this._items[Symbol.iterator](); }
}

// Only the selectors the page uses: "*", "tag" and "tag.class".
function matches(e, sel) {
  if (sel === "*") return true;
  const [tag, cls] = sel.split(".");
  return e.tagName === tag.toUpperCase() && (!cls || e.classList.contains(cls));
}

module.exports = { makeDocument };
