const FOCUS_ATTRS = [
  "data-advance-order-id",
  "data-collect-order-id",
  "data-cancel-order-id",
];

const lastAppliedPatchHtml = new Map();

export const LIVE_STATUS_KEYS = {
  connecting: "client_live_connecting",
  connected: "client_live_connected",
  reconnecting: "client_live_reconnecting",
};

function parseElementPatch(raw) {
  const lines = String(raw).split("\n");
  let selector = "";
  let mode = "outer";
  const elements = [];
  let inElements = false;
  for (const line of lines) {
    if (!inElements && line.startsWith("selector ")) {
      selector = line.slice("selector ".length).trim();
    } else if (!inElements && line.startsWith("mode ")) {
      mode = line.slice("mode ".length).trim();
    } else if (!inElements && line.startsWith("elements ")) {
      inElements = true;
      elements.push(line.slice("elements ".length));
    } else if (inElements) {
      elements.push(line);
    }
  }
  return { selector, mode, html: elements.join("\n") };
}

const FOCUSABLE_SELECTOR =
  "button, a[href], input, select, textarea, [tabindex]";

function escapeAttributeValue(value) {
  if (typeof CSS !== "undefined" && typeof CSS.escape === "function") {
    return CSS.escape(value);
  }
  return String(value).replace(/["\\]/g, "\\$&");
}

function focusableWithin(holder) {
  if (!holder) return null;
  if (holder.matches?.(FOCUSABLE_SELECTOR)) return holder;
  return holder.querySelector?.(FOCUSABLE_SELECTOR) ?? null;
}

function captureFocus() {
  const active = document.activeElement;
  if (!active || active === document.body) return null;
  for (const attr of FOCUS_ATTRS) {
    const holder = active.closest?.(`[${attr}]`);
    const value = holder?.getAttribute(attr);
    if (value) return { type: "attr", attr, value };
  }
  if (active.id) return { type: "id", value: active.id };
  return null;
}

function restoreFocus(previous, fallbackFocusId) {
  if (!previous) return;
  let target = null;
  if (previous.type === "attr") {
    const holder = document.querySelector(
      `[${previous.attr}="${escapeAttributeValue(previous.value)}"]`,
    );
    target = focusableWithin(holder);
  } else if (previous.type === "id") {
    target = document.getElementById(previous.value);
  }
  if (!target && fallbackFocusId) target = document.getElementById(fallbackFocusId);
  target?.focus?.();
}

export function applyElementPatch(raw, options = {}) {
  const { selector, mode, html } = parseElementPatch(raw);
  if (!selector) return;
  const cacheKey = `${mode}\u0000${selector}`;
  const replaceMode = mode === "outer" || mode === "replace";
  const target = document.querySelector(selector);
  if (!target) {
    lastAppliedPatchHtml.delete(cacheKey);
    return;
  }
  if (replaceMode && lastAppliedPatchHtml.get(cacheKey) === html) return;
  const previousFocus = captureFocus();
  if (mode === "remove") {
    target.remove();
    lastAppliedPatchHtml.delete(cacheKey);
    restoreFocus(previousFocus, options.fallbackFocusId);
    return;
  }
  const template = document.createElement("template");
  template.innerHTML = html;
  const fragment = template.content;
  if (replaceMode) {
    const replacement = fragment.firstElementChild;
    if (!replacement) return;
    if (target.outerHTML === replacement.outerHTML) {
      lastAppliedPatchHtml.set(cacheKey, html);
      return;
    }
    target.replaceWith(replacement);
    lastAppliedPatchHtml.set(cacheKey, html);
    restoreFocus(previousFocus, options.fallbackFocusId);
    return;
  }
  if (mode === "inner") {
    target.replaceChildren(fragment);
  } else if (mode === "prepend") {
    target.prepend(fragment);
  } else if (mode === "append") {
    target.append(fragment);
  } else if (mode === "before") {
    target.before(fragment);
  } else if (mode === "after") {
    target.after(fragment);
  }
  restoreFocus(previousFocus, options.fallbackFocusId);
}

export function openDatastarSse({
  url,
  retryMs = 0,
  fallbackFocusId = "",
  onPatch,
  onSignals,
  onStatus,
}) {
  if (!url) {
    return { reconnect() {}, close() {} };
  }

  let source = null;
  let reconnectNoticeTimer = null;
  let stopped = false;
  let status = "";

  function setStatus(state) {
    if (state === status) return;
    status = state;
    onStatus?.(state);
  }

  function clearReconnectNotice() {
    if (reconnectNoticeTimer) {
      clearTimeout(reconnectNoticeTimer);
      reconnectNoticeTimer = null;
    }
  }

  function markConnected() {
    clearReconnectNotice();
    setStatus("connected");
  }

  function scheduleReconnectNotice() {
    if (reconnectNoticeTimer) return;
    if (retryMs <= 0) {
      setStatus("reconnecting");
      return;
    }
    reconnectNoticeTimer = setTimeout(() => {
      reconnectNoticeTimer = null;
      setStatus("reconnecting");
    }, retryMs);
  }

  function connect() {
    if (stopped) return;
    if (source) {
      source.close();
      source = null;
    }
    clearReconnectNotice();
    setStatus("connecting");
    const es = new EventSource(url);
    source = es;
    es.addEventListener("datastar-patch-elements", (event) => {
      if (source !== es) return;
      applyElementPatch(event.data, { fallbackFocusId });
      onPatch?.(event);
    });
    es.addEventListener("datastar-patch-signals", (event) => {
      if (source !== es) return;
      markConnected();
      onSignals?.(event);
    });
    es.addEventListener("open", () => {
      if (source === es) markConnected();
    });
    es.addEventListener("error", () => {
      if (source === es) scheduleReconnectNotice();
    });
  }

  function reconnect() {
    if (!stopped) connect();
  }

  function close() {
    stopped = true;
    clearReconnectNotice();
    if (source) {
      source.close();
      source = null;
    }
  }

  connect();
  return { reconnect, close };
}
