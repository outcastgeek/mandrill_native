import {
  formatCents,
  localePath,
  notifyError,
  notifySuccess,
  onUiButtonAction,
  postJsonWithCsrf,
  readMenuCatalog,
  signOutAndRedirect,
} from "./ui_boot.js";
import { computeClientUnitPrice } from "./order_bag.js";
import { initCafeAgent } from "./cafe_agent.js";

window.__cafePickupReady = true;

function initPickupPage() {
  const catalog = readMenuCatalog();
  const bySlug = new Map(catalog.map((it) => [it.slug, it]));

  const placeForm = document.getElementById("place-order-form");
  const placeSubmitBtn = document.getElementById("place-order-submit-btn");
  const placeStatus = document.getElementById("place-order-status");
  const itemSelect = document.getElementById("pickup-order-item");
  const sizeCtrl = document.getElementById("pickup-order-size");
  const tempGroup = document.getElementById("pickup-order-temp");
  const milkSelect = document.getElementById("pickup-order-milk");
  const extraSwitch = document.getElementById("pickup-order-extra-shot");
  const qtyInput = document.getElementById("pickup-order-qty");
  const noteWrap = document.getElementById("pickup-order-note");
  const pricePreview = document.getElementById("pickup-price-preview");

  const collectForm = document.getElementById("collect-form");
  const collectSubmitBtn = document.getElementById("collect-submit-btn");
  const collectItem = document.getElementById("collect-item");
  const collectNote = document.getElementById("collect-note");
  const collectStatus = document.getElementById("collect-status");

  const cancelDialog = document.getElementById("cancel-order-dialog");
  const cancelDesc = document.getElementById("cancel-order-description");
  const logoutBtn = document.getElementById("pickup-logout-btn");

  function setStatus(el, msg, ok) {
    if (!el) return;
    el.textContent = msg;
    el.className = `status-msg show ${ok ? "ok" : "err"}`;
  }

  const orderState = {
    item: catalog[0]?.slug || "espresso",
    size: "medium",
    temperature: "hot",
    milk: "whole",
    extra_shot: false,
    quantity: 1,
  };
  let collectSlug = catalog[0]?.slug || "espresso";

  function currentOrderPayload() {
    const rawQty = Number(orderState.quantity);
    const quantity = Number.isFinite(rawQty) && rawQty >= 1 ? Math.trunc(rawQty) : 1;
    const note = (
      noteWrap?.api?.getValue?.() ??
      noteWrap?.value ??
      noteWrap?.querySelector("textarea")?.value ??
      ""
    ).trim();
    return {
      item: orderState.item,
      size: orderState.size,
      temperature: orderState.temperature,
      milk: orderState.milk,
      extra_shot: Boolean(orderState.extra_shot),
      quantity,
      note,
    };
  }

  function updatePickupPreview() {
    if (!pricePreview) return;
    const payload = currentOrderPayload();
    const drink = bySlug.get(payload.item);
    const base = drink ? drink.price_cents : 350;
    const unit = computeClientUnitPrice(base, payload);
    const total = unit * payload.quantity;
    pricePreview.textContent = `${formatCents(unit)} each · Total ${formatCents(total)}`;
  }

  itemSelect?.addEventListener("valuechange", (ev) => {
    if (ev.detail?.value) orderState.item = ev.detail.value;
    updatePickupPreview();
  });
  sizeCtrl?.addEventListener("valuechange", (ev) => {
    if (ev.detail?.value) orderState.size = ev.detail.value;
    updatePickupPreview();
  });
  tempGroup?.addEventListener("valuechange", (ev) => {
    if (ev.detail?.value) orderState.temperature = ev.detail.value;
    updatePickupPreview();
  });
  milkSelect?.addEventListener("valuechange", (ev) => {
    if (ev.detail?.value) orderState.milk = ev.detail.value;
    updatePickupPreview();
  });
  extraSwitch?.addEventListener("checkedchange", (ev) => {
    orderState.extra_shot = Boolean(ev.detail?.value);
    updatePickupPreview();
  });
  const onPickupQty = (ev) => {
    const v = Number(ev.detail?.value);
    if (Number.isFinite(v) && v >= 1) orderState.quantity = Math.trunc(v);
    updatePickupPreview();
  };
  qtyInput?.addEventListener("valuechange", onPickupQty);
  qtyInput?.addEventListener("valuecommit", onPickupQty);
  collectItem?.addEventListener("valuechange", (ev) => {
    if (ev.detail?.value) collectSlug = ev.detail.value;
  });
  updatePickupPreview();

  if (placeForm) {
    placeForm.addEventListener("submit", async (ev) => {
      ev.preventDefault();
      const payload = currentOrderPayload();
      if (placeSubmitBtn) placeSubmitBtn.disabled = true;
      setStatus(placeStatus, "Submitting coffee order...", true);
      try {
        const res = await postJsonWithCsrf("/orders", payload);
        if (!res.ok) {
          const msg = `Order rejected (${res.status}): ${res.data.error || "invalid_request"}`;
          setStatus(placeStatus, msg, false);
          notifyError("Order rejected", msg);
          return;
        }
        const order = res.data;
        setStatus(
          placeStatus,
          `Order #${order.order_id} (${order.item}, ${order.formatted_total}) placed! Reloading...`,
          true,
        );
        notifySuccess(`Order #${order.order_id} placed`, order.formatted_total);
        setTimeout(() => window.location.reload(), 450);
      } catch (err) {
        setStatus(placeStatus, `Network error: ${String(err)}`, false);
        notifyError("Network error", String(err));
      } finally {
        if (placeSubmitBtn) placeSubmitBtn.disabled = false;
      }
    });
  }

  if (collectForm) {
    collectForm.addEventListener("submit", async (ev) => {
      ev.preventDefault();
      const item = collectSlug || collectItem?.api?.getValue?.() || "espresso";
      const note =
        (collectNote?.value ?? collectNote?.querySelector("input")?.value ?? "").trim() ||
        "freshly poured";
      if (collectSubmitBtn) collectSubmitBtn.disabled = true;
      setStatus(collectStatus, "Recording counter pickup...", true);
      try {
        const res = await postJsonWithCsrf("/pickup/collect", { item, note });
        if (!res.ok) {
          const msg = `Pickup failed (${res.status}): ${res.data.error || "rejected"}`;
          setStatus(collectStatus, msg, false);
          notifyError("Pickup failed", msg);
          return;
        }
        setStatus(
          collectStatus,
          `Order #${res.data.order_id} (${res.data.item}) recorded! Reloading...`,
          true,
        );
        notifySuccess(`Order #${res.data.order_id} collected`);
        setTimeout(() => window.location.reload(), 450);
      } catch (err) {
        setStatus(collectStatus, `Network error: ${String(err)}`, false);
      } finally {
        if (collectSubmitBtn) collectSubmitBtn.disabled = false;
      }
    });
  }

  document.querySelectorAll("[data-collect-order-id]").forEach((btnWrap) => {
    onUiButtonAction(btnWrap, async () => {
      const orderId = Number(btnWrap.getAttribute("data-collect-order-id"));
      if (!Number.isInteger(orderId) || orderId <= 0) return;
      const res = await postJsonWithCsrf("/pickup/collect", { order_id: orderId });
      if (!res.ok) {
        notifyError("Collect failed", res.data.error || `HTTP ${res.status}`);
        return;
      }
      notifySuccess(`Order #${orderId} collected`, "Enjoy your coffee!");
      setTimeout(() => window.location.reload(), 350);
    });
  });

  document.querySelectorAll("[data-cancel-order-id]").forEach((btnWrap) => {
    onUiButtonAction(btnWrap, async () => {
      const orderId = Number(btnWrap.getAttribute("data-cancel-order-id"));
      const itemLabel = btnWrap.getAttribute("data-cancel-order-label") || `Order #${orderId}`;
      if (!Number.isInteger(orderId) || orderId <= 0) return;

      let confirmed = false;
      if (cancelDialog?.api?.open) {
        if (cancelDesc) {
          cancelDesc.textContent = `Cancel ${itemLabel}? Orders can only be cancelled while in the placed state.`;
        }
        const result = await cancelDialog.api.open();
        confirmed = result?.returnValue === "confirm";
      } else {
        confirmed = window.confirm(`Cancel ${itemLabel}?`);
      }
      if (!confirmed) return;

      const res = await postJsonWithCsrf("/orders/cancel", { order_id: orderId });
      if (!res.ok) {
        notifyError("Cancel failed", res.data.error || `HTTP ${res.status}`);
        return;
      }
      notifySuccess(`Order #${orderId} cancelled`);
      setTimeout(() => window.location.reload(), 350);
    });
  });

  onUiButtonAction(logoutBtn, () => signOutAndRedirect(localePath("/login")));
  initCafeAgent();
}

if (document.readyState === "loading") {
  document.addEventListener("DOMContentLoaded", initPickupPage);
} else {
  initPickupPage();
}
