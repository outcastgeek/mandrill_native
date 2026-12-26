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
import { initLiveQueue } from "./live_queue.js";

window.__cafePickupReady = true;

function initPickupPage() {
  const cancelDialog = document.getElementById("cancel-order-dialog");
  const cancelDesc = document.getElementById("cancel-order-description");
  const logoutBtn = document.getElementById("pickup-logout-btn");
  const liveStatus = document.getElementById("pickup-live-status");
  let ordersStream = null;

  function setLiveStatus(state) {
    if (!liveStatus) return;
    liveStatus.textContent = message(LIVE_STATUS_KEYS[state]);
    liveStatus.className = state === "connected" ? "badge badge-ok" : "badge";
  }

  function bindOrderActions(scopeEl) {
    scopeEl?.querySelectorAll("[data-collect-order-id]").forEach((btnWrap) => {
      if (btnWrap.dataset.boundCollect === "1") return;
      btnWrap.dataset.boundCollect = "1";
      onUiButtonAction(btnWrap, async () => {
        const orderId = Number(btnWrap.getAttribute("data-collect-order-id"));
        if (!Number.isInteger(orderId) || orderId <= 0) return;
        const res = await postJsonWithCsrf("/pickup/collect", { order_id: orderId });
        if (!res.ok) {
          notifyError(message("client_pickup_collect_failed"), serverErrorText(res.data, res.status));
          return;
        }
        notifySuccess(
          message("client_pickup_collect_title", { id: orderId }),
          message("client_pickup_collect_desc"),
        );
      });
    });

    scopeEl?.querySelectorAll("[data-cancel-order-id]").forEach((btnWrap) => {
      if (btnWrap.dataset.boundCancel === "1") return;
      btnWrap.dataset.boundCancel = "1";
      onUiButtonAction(btnWrap, async () => {
        const orderId = Number(btnWrap.getAttribute("data-cancel-order-id"));
        const itemLabel = btnWrap.getAttribute("data-cancel-order-label") || `#${orderId}`;
        if (!Number.isInteger(orderId) || orderId <= 0) return;

        let confirmed = false;
        if (cancelDialog?.api?.open) {
          if (cancelDesc) {
            cancelDesc.textContent = message("client_pickup_cancel_desc", { label: itemLabel });
          }
          const result = await cancelDialog.api.open();
          confirmed = result?.returnValue === "confirm";
        } else {
          confirmed = window.confirm(message("client_pickup_cancel_fallback", { label: itemLabel }));
        }
        if (!confirmed) return;

        const res = await postJsonWithCsrf("/orders/cancel", { order_id: orderId });
        if (!res.ok) {
          notifyError(message("client_pickup_cancel_failed"), serverErrorText(res.data, res.status));
          return;
        }
        notifySuccess(message("client_pickup_cancelled", { id: orderId }));
      });
    });
  }

  function ensureOrdersStream() {
    const streamUrl = document.body.dataset.pickupOrdersStream;
    if (!streamUrl) return;
    if (ordersStream) return;
    ordersStream = openDatastarSse({
      url: streamUrl,
      retryMs: Number(document.body.dataset.pickupRetryMs) || 0,
      fallbackFocusId: "pickup-orders",
      onStatus: setLiveStatus,
      onPatch: () => {
        const body = document.getElementById("pickup-orders-body");
        if (body) bindOrderActions(body);
      },
    });
  }

  window.addEventListener("beforeunload", () => {
    ordersStream?.close();
    ordersStream = null;
  });

  bindOrderActions(document);
  onUiButtonAction(logoutBtn, () => signOutAndRedirect(localePath("/login")));
  initCafeAgent();
  initLiveQueue();
  ensureOrdersStream();
}

if (document.readyState === "loading") {
  document.addEventListener("DOMContentLoaded", initPickupPage);
} else {
  initPickupPage();
}
