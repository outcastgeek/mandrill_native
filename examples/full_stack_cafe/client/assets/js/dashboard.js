import {
  localePath,
  notifyError,
  notifySuccess,
  onUiButtonAction,
  postJsonWithCsrf,
  readJsonSafe,
  signOutAndRedirect,
} from "./ui_boot.js";
import { initCafeAgent } from "./cafe_agent.js";

window.__dashboardReady = true;

function nextLabelForStatus(status) {
  if (status === "placed") return "Start Preparing";
  if (status === "preparing") return "Mark Ready";
  return "";
}

function progressForStatus(status) {
  if (status === "placed") return 25;
  if (status === "preparing") return 65;
  if (status === "ready") return 95;
  return 100;
}

function initDashboard() {
  const sseBtn = document.getElementById("sse-refresh-btn");
  const sseStatus = document.getElementById("sse-status");
  const sseLog = document.getElementById("sse-log");
  const wsBtn = document.getElementById("dash-ws-send");
  const wsLog = document.getElementById("dash-ws-log");
  const logoutBtn = document.getElementById("dash-logout-btn");
  const refreshBaristaBtn = document.getElementById("barista-refresh-btn");
  const baristaList = document.getElementById("barista-queue-list");
  const baristaCount = document.getElementById("barista-open-count");
  const baristaStatus = document.getElementById("barista-queue-status");

  function appendLine(el, line) {
    if (!el) return;
    el.textContent = (el.textContent ? `${el.textContent}\n` : "") + line;
    el.scrollTop = el.scrollHeight;
  }

  function showBaristaStatus(msg, ok) {
    if (!baristaStatus) return;
    baristaStatus.textContent = msg;
    baristaStatus.className = `status-msg show ${ok ? "ok" : "err"}`;
  }

  async function advanceOrder(orderId) {
    const res = await postJsonWithCsrf("/dashboard/orders/advance", {
      order_id: orderId,
    });
    if (!res.ok) {
      const msg = `Advance failed (${res.status}): ${res.data.error || "rejected"}`;
      showBaristaStatus(msg, false);
      notifyError("Advance failed", msg);
      return;
    }
    const updated = res.data;
    showBaristaStatus(
      `Order #${updated.order_id} moved to ${updated.status}.`,
      true,
    );
    notifySuccess(`Order #${updated.order_id}`, `Status: ${updated.status}`);
    await refreshBaristaQueue();
  }

  function bindAdvanceButtons(scopeEl) {
    scopeEl.querySelectorAll("[data-advance-order-id]").forEach((btnWrap) => {
      if (btnWrap.dataset.boundAdvance === "1") return;
      btnWrap.dataset.boundAdvance = "1";
      onUiButtonAction(btnWrap, async () => {
        const orderId = Number(btnWrap.getAttribute("data-advance-order-id"));
        if (Number.isInteger(orderId) && orderId > 0) {
          await advanceOrder(orderId);
        }
      });
    });
  }

  async function refreshBaristaQueue() {
    if (!baristaList) return;
    try {
      const resp = await fetch("/orders?scope=barista", {
        credentials: "same-origin",
      });
      const data = await readJsonSafe(resp);
      if (!resp.ok || !Array.isArray(data.orders)) {
        showBaristaStatus(
          `Queue refresh failed (${resp.status}): ${data.error || "error"}`,
          false,
        );
        return;
      }
      if (baristaCount) baristaCount.textContent = String(data.orders.length);
      baristaList.replaceChildren();
      if (data.orders.length === 0) {
        const p = document.createElement("p");
        p.className = "muted";
        p.textContent = "All customer orders are caught up.";
        baristaList.append(p);
        return;
      }
      for (const order of data.orders) {
        const card = document.createElement("article");
        card.className = "order-card";

        const head = document.createElement("div");
        head.className = "order-head";
        const title = document.createElement("strong");
        title.textContent = `#${order.order_id} · ${order.item} x${order.quantity}`;
        const pill = document.createElement("span");
        pill.className = `status-pill status-${order.status}`;
        pill.textContent = order.status;
        head.append(title, pill);

        const specs = document.createElement("p");
        specs.className = "muted";
        specs.textContent = `${order.username} · ${order.size} · ${order.temperature} · ${order.milk} milk${order.extra_shot ? " · +shot" : ""} · ${order.formatted_total}${order.note ? ` · "${order.note}"` : ""}`;

        const prog = document.createElement("ui-progress");
        prog.setAttribute("value", String(progressForStatus(order.status)));
        prog.innerHTML = `<ui-progress-label>Order #${order.order_id} progress</ui-progress-label><ui-progress-value></ui-progress-value><ui-progress-track><ui-progress-indicator></ui-progress-indicator></ui-progress-track>`;

        card.append(head, specs, prog);

        const nextLabel = nextLabelForStatus(order.status);
        if (nextLabel) {
          const actions = document.createElement("div");
          actions.className = "actions";
          const wrap = document.createElement("ui-button");
          wrap.setAttribute("data-advance-order-id", String(order.order_id));
          wrap.setAttribute(
            "data-agent-confirm",
            `${nextLabel} for order #${order.order_id}?`,
          );
          const btn = document.createElement("button");
          btn.type = "button";
          btn.setAttribute("data-variant", "solid");
          btn.textContent = `${nextLabel} #${order.order_id}`;
          wrap.append(btn);
          actions.append(wrap);
          card.append(actions);
        }

        baristaList.append(card);
      }
      bindAdvanceButtons(baristaList);
    } catch (err) {
      showBaristaStatus(`Network error: ${String(err)}`, false);
    }
  }

  let activeEs = null;

  function pullTelemetrySse() {
    if (activeEs) {
      activeEs.close();
      activeEs = null;
    }
    if (sseStatus) {
      sseStatus.textContent = "Streaming /dashboard/stream (WatchReceiver)...";
      sseStatus.className = "badge";
    }
    const es = new EventSource("/dashboard/stream?max_events=0");
    activeEs = es;
    es.addEventListener("datastar-patch-elements", (ev) => {
      appendLine(sseLog, `[datastar-patch-elements] ${ev.data}`);
    });
    es.addEventListener("datastar-patch-signals", (ev) => {
      appendLine(sseLog, `[datastar-patch-signals] ${ev.data}`);
      try {
        const raw = ev.data.replace(/^signals\s+/, "");
        const sig = JSON.parse(raw);
        const pidEl = document.getElementById("metric-pid");
        const rssEl = document.getElementById("metric-rss");
        const opsEl = document.getElementById("metric-active-ops");
        const rssMeter = document.getElementById("meter-rss");
        const opsMeter = document.getElementById("meter-active-ops");
        if (pidEl && sig.pid !== undefined) pidEl.textContent = String(sig.pid);
        if (rssEl && sig.rss_bytes !== undefined) rssEl.textContent = String(sig.rss_bytes);
        if (opsEl && sig.active_ops !== undefined) opsEl.textContent = String(sig.active_ops);
        if (rssMeter && sig.rss_bytes !== undefined) {
          rssMeter.value = Math.round(Number(sig.rss_bytes) / (1024 * 1024));
        }
        if (opsMeter && sig.active_ops !== undefined) {
          opsMeter.value = Number(sig.active_ops);
        }
      } catch {
        // Ignore non-JSON signal frames
      }
      if (sseStatus) {
        sseStatus.textContent = "Live WatchReceiver SSE Connected";
        sseStatus.className = "badge badge-ok";
      }
    });
    es.addEventListener("error", () => {
      if (sseStatus && !sseStatus.textContent.includes("Connected")) {
        sseStatus.textContent = "Stream Reconnecting...";
        sseStatus.className = "badge";
      }
    });
  }

  window.addEventListener("beforeunload", () => {
    if (activeEs) {
      activeEs.close();
      activeEs = null;
    }
  });

  if (baristaList) bindAdvanceButtons(baristaList);
  onUiButtonAction(refreshBaristaBtn, refreshBaristaQueue);
  onUiButtonAction(sseBtn, pullTelemetrySse);
  onUiButtonAction(wsBtn, () => {
    const proto = location.protocol === "https:" ? "wss://" : "ws://";
    const ws = new WebSocket(`${proto}${location.host}/ws/orders`);
    ws.addEventListener("open", () => {
      appendLine(wsLog, "[send] operator-health-ping");
      ws.send("operator-health-ping");
    });
    ws.addEventListener("message", (ev) => {
      appendLine(wsLog, `[recv] ${ev.data}`);
      ws.close();
    });
  });
  onUiButtonAction(logoutBtn, () => signOutAndRedirect(localePath("/login")));

  initCafeAgent();
  pullTelemetrySse();
}

if (document.readyState === "loading") {
  document.addEventListener("DOMContentLoaded", initDashboard);
} else {
  initDashboard();
}
