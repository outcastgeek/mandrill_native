import {
  localePath,
  message,
  notifyError,
  notifySuccess,
  onUiButtonAction,
  postJsonWithCsrf,
  serverErrorText,
  signOutAndRedirect,
} from "./ui_boot.js";
import { initCafeAgent } from "./cafe_agent.js";
import { LIVE_STATUS_KEYS, openDatastarSse } from "./datastar_sse.js";

window.__dashboardReady = true;

function statusLabel(status) {
  const key = `status_${status}`;
  const text = message(key);
  return text === key ? status : text;
}

function initDashboard() {
  const liveStatus = document.getElementById("dash-live-status");
  const logoutBtn = document.getElementById("dash-logout-btn");
  const refreshBtn = document.getElementById("barista-refresh-btn");
  const baristaStatus = document.getElementById("barista-queue-status");
  let liveStream = null;

  function setLiveStatus(state) {
    if (!liveStatus) return;
    liveStatus.textContent = message(LIVE_STATUS_KEYS[state]);
    liveStatus.className = state === "connected" ? "badge badge-ok" : "badge";
  }

  function showBaristaStatus(msg, ok) {
    if (!baristaStatus) return;
    baristaStatus.textContent = msg;
    baristaStatus.className = `status-msg show ${ok ? "ok" : "err"}`;
  }

  function bindAdvanceButtons(scopeEl) {
    scopeEl?.querySelectorAll("[data-advance-order-id]").forEach((btnWrap) => {
      if (btnWrap.dataset.boundAdvance === "1") return;
      btnWrap.dataset.boundAdvance = "1";
      onUiButtonAction(btnWrap, async () => {
        const orderId = Number(btnWrap.getAttribute("data-advance-order-id"));
        if (!Number.isInteger(orderId) || orderId <= 0) return;
        const res = await postJsonWithCsrf("/dashboard/orders/advance", { order_id: orderId });
        if (!res.ok) {
          const msg = serverErrorText(res.data, res.status);
          showBaristaStatus(msg, false);
          notifyError(message("client_dash_advance_failed"), msg);
          return;
        }
        const updated = res.data;
        const moved = message("client_dash_order_moved", {
          id: updated.order_id,
          status: statusLabel(updated.status),
        });
        showBaristaStatus(moved, true);
        notifySuccess(message("client_order_progress_label", { id: updated.order_id }), moved);
      });
    });
  }

  function ensureLiveStream() {
    const streamUrl = document.body.dataset.dashboardStream || "/dashboard/stream";
    const retryMs = Number(document.body.dataset.dashboardRetryMs) || 0;
    if (liveStream) {
      liveStream.reconnect();
      return;
    }
    liveStream = openDatastarSse({
      url: streamUrl,
      retryMs,
      fallbackFocusId: "barista-refresh-btn",
      onStatus: setLiveStatus,
      onPatch: () => {
        const list = document.getElementById("barista-queue-list");
        if (list) bindAdvanceButtons(list);
      },
    });
  }

  window.addEventListener("beforeunload", () => {
    liveStream?.close();
    liveStream = null;
  });

  const baristaList = document.getElementById("barista-queue-list");
  if (baristaList) bindAdvanceButtons(baristaList);
  onUiButtonAction(refreshBtn, ensureLiveStream);
  onUiButtonAction(logoutBtn, () => signOutAndRedirect(localePath("/login")));

  initCafeAgent();
  ensureLiveStream();
}

if (document.readyState === "loading") {
  document.addEventListener("DOMContentLoaded", initDashboard);
} else {
  initDashboard();
}
