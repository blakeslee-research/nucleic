// Vault V0 spike: page-side readback. Never relies on accessibility to read a value back.
// Every input/change event, and any value change seen by a 250 ms poll (catches sets that fire no
// event), is shown in the on-page indicator and sent to the serving http.server as a GET, so the
// server log is the objective record: /r?p=<page>&f=<field>&ev=<event>&trusted=<0|1>&len=<value.length>&state=<state length>&type=<input type>
// Only lengths are reported, never the value itself.
(function () {
  const page = document.documentElement.dataset.page || location.pathname;
  const last = new WeakMap();
  function stateLen(el) {
    return typeof el.__stateLen === "function" ? el.__stateLen() : -1;
  }
  function report(el, ev, trusted) {
    const f = el.dataset.field || el.id || el.name || "?";
    const len = el.value.length;
    const st = stateLen(el);
    last.set(el, len + "/" + st + "/" + el.type);
    const ind = document.getElementById("ind-" + f) || document.getElementById("ind");
    const line = `${f}: ev=${ev}${trusted ? "(trusted)" : "(untrusted)"} len=${len} state=${st} type=${el.type}`;
    if (ind) ind.textContent = line;
    const q = new URLSearchParams({ p: page, f, ev, trusted: trusted ? 1 : 0, len, state: st, type: el.type });
    fetch("/r?" + q.toString(), { cache: "no-store" }).catch(() => {});
  }
  function watch(el) {
    el.addEventListener("input", (e) => report(el, "input", e.isTrusted));
    el.addEventListener("change", (e) => report(el, "change", e.isTrusted));
    el.addEventListener("keydown", (e) => report(el, "keydown", e.isTrusted));
    el.addEventListener("focus", (e) => report(el, "focus", e.isTrusted));
    el.addEventListener("blur", (e) => report(el, "blur", e.isTrusted));
    last.set(el, el.value.length + "/" + stateLen(el) + "/" + el.type);
    setInterval(() => {
      const now = el.value.length + "/" + stateLen(el) + "/" + el.type;
      if (now !== last.get(el)) report(el, "poll", false);
    }, 250);
  }
  window.vaultWatch = watch;
  function scan(root) {
    root.querySelectorAll("input[data-field]").forEach(watch);
  }
  if (document.readyState === "loading") {
    document.addEventListener("DOMContentLoaded", () => scan(document));
  } else {
    scan(document);
  }
})();
