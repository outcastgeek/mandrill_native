import {
  formatCents,
  localePath,
  notifyError,
  notifySuccess,
  onUiButtonAction,
  postJsonWithCsrf,
  readMenuCatalog,
  readPageBootstrap,
} from "./ui_boot.js";

const BAG_STORAGE_KEY = "cafe_order_bag_v1";

const SIZE_SURCHARGE = { small: 0, medium: 75, large: 150 };
const MILK_SURCHARGE = { whole: 0, none: 0, oat: 75, almond: 75 };
const EXTRA_SHOT_CENTS = 125;

export function computeClientUnitPrice(baseCents, custom) {
  const sizeAdd = SIZE_SURCHARGE[custom.size] ?? 0;
  const milkAdd = MILK_SURCHARGE[custom.milk] ?? 0;
  const shotAdd = custom.extra_shot ? EXTRA_SHOT_CENTS : 0;
  return baseCents + sizeAdd + milkAdd + shotAdd;
}

export function loadOrderBag() {
  try {
    const raw = sessionStorage.getItem(BAG_STORAGE_KEY);
    if (!raw) return [];
    const parsed = JSON.parse(raw);
    return Array.isArray(parsed) ? parsed : [];
  } catch {
    return [];
  }
}

export function saveOrderBag(items) {
  sessionStorage.setItem(BAG_STORAGE_KEY, JSON.stringify(items));
}

export function initOrderExperience() {
  const catalog = readMenuCatalog();
  const bySlug = new Map(catalog.map((it) => [it.slug, it]));
  const bootstrap = readPageBootstrap();

  const dialogEl = document.getElementById("drink-customizer-dialog");
  const titleEl = document.getElementById("customizer-title");
  const descEl = document.getElementById("customizer-desc");
  const sizeEl = document.getElementById("customizer-size");
  const tempEl = document.getElementById("customizer-temp");
  const milkEl = document.getElementById("customizer-milk");
  const extraEl = document.getElementById("customizer-extra-shot");
  const qtyEl = document.getElementById("customizer-qty");
  const noteEl = document.getElementById("customizer-note");
  const previewEl = document.getElementById("customizer-price-preview");
  const addBagBtn = document.getElementById("customizer-add-btn");
  const orderNowBtn = document.getElementById("customizer-order-now-btn");
  const customizerStatus = document.getElementById("customizer-status");

  const drawerEl = document.getElementById("order-bag-drawer");
  const bagCountBadge = document.getElementById("nav-bag-count");
  const bagListEl = document.getElementById("bag-items-list");
  const bagEmptyEl = document.getElementById("bag-empty-msg");
  const bagTotalEl = document.getElementById("bag-total-value");
  const bagCheckoutBtn = document.getElementById("bag-checkout-btn");
  const bagClearBtn = document.getElementById("bag-clear-btn");
  const bagStatusEl = document.getElementById("bag-status");

  let activeDrink = catalog[0] || {
    slug: "espresso",
    name: "Espresso",
    price_cents: 350,
    formatted_price: "$3.50",
    description: "",
  };

  let customState = {
    size: "medium",
    temperature: "hot",
    milk: "whole",
    extra_shot: false,
    quantity: 1,
  };

  function currentCustomization() {
    const rawQty = Number(customState.quantity);
    const quantity = Number.isFinite(rawQty) && rawQty >= 1 ? Math.trunc(rawQty) : 1;
    const note = (
      noteEl?.api?.getValue?.() ??
      noteEl?.value ??
      noteEl?.querySelector("textarea")?.value ??
      ""
    ).trim();
    return {
      size: customState.size || "medium",
      temperature: customState.temperature || "hot",
      milk: customState.milk || "whole",
      extra_shot: Boolean(customState.extra_shot),
      quantity,
      note,
    };
  }

  function updatePricePreview() {
    if (!previewEl) return;
    const custom = currentCustomization();
    const unit = computeClientUnitPrice(activeDrink.price_cents, custom);
    const total = unit * custom.quantity;
    previewEl.textContent = `${formatCents(unit)} each · Total ${formatCents(total)}`;
  }

  function setStatus(el, msg, ok) {
    if (!el) return;
    el.textContent = msg;
    el.className = `status-msg show ${ok ? "ok" : "err"}`;
  }

  function openCustomizerFor(slug) {
    const found = bySlug.get(slug);
    if (found) activeDrink = found;
    if (titleEl) titleEl.textContent = `Customize ${activeDrink.name}`;
    if (descEl) {
      descEl.textContent = `${activeDrink.description || ""} Base price ${formatCents(activeDrink.price_cents)}.`;
    }
    customState = {
      size: "medium",
      temperature: "hot",
      milk: "whole",
      extra_shot: false,
      quantity: 1,
    };
    if (sizeEl?.api?.setValue) sizeEl.api.setValue("medium");
    if (tempEl?.api?.setValue) tempEl.api.setValue("hot");
    if (milkEl?.api?.setValue) milkEl.api.setValue("whole");
    if (extraEl?.api?.setChecked) extraEl.api.setChecked(false);
    if (qtyEl?.api?.setValue) qtyEl.api.setValue(1);
    if (noteEl?.api?.setValue) {
      noteEl.api.setValue("");
    } else if (noteEl?.querySelector("textarea")) {
      noteEl.querySelector("textarea").value = "";
    }
    if (customizerStatus) customizerStatus.className = "status-msg";
    updatePricePreview();
    if (dialogEl?.api?.open) {
      dialogEl.api.open();
    } else if (dialogEl) {
      dialogEl.open = true;
    }
  }

  function renderBag() {
    const bag = loadOrderBag();
    const totalCups = bag.reduce((acc, it) => acc + (it.quantity || 1), 0);
    if (bagCountBadge) {
      bagCountBadge.textContent = String(totalCups);
    }
    if (!bagListEl) return;
    bagListEl.replaceChildren();
    if (bag.length === 0) {
      if (bagEmptyEl) bagEmptyEl.hidden = false;
      if (bagTotalEl) bagTotalEl.textContent = "$0.00";
      if (bagCheckoutBtn) bagCheckoutBtn.disabled = true;
      return;
    }
    if (bagEmptyEl) bagEmptyEl.hidden = true;
    if (bagCheckoutBtn) bagCheckoutBtn.disabled = false;

    let grandTotal = 0;
    bag.forEach((entry, idx) => {
      const unit = computeClientUnitPrice(entry.base_price_cents, entry);
      const lineTotal = unit * entry.quantity;
      grandTotal += lineTotal;

      const li = document.createElement("li");
      li.className = "bag-item";

      const info = document.createElement("div");
      const strong = document.createElement("strong");
      strong.textContent = `${entry.name} x${entry.quantity}`;
      const meta = document.createElement("div");
      meta.className = "muted";
      meta.textContent = `${entry.size} · ${entry.temperature} · ${entry.milk} milk${entry.extra_shot ? " · +shot" : ""}${entry.note ? ` · "${entry.note}"` : ""}`;
      info.append(strong, meta);

      const right = document.createElement("div");
      right.className = "actions";
      const priceSpan = document.createElement("span");
      priceSpan.className = "price-pill";
      priceSpan.textContent = formatCents(lineTotal);

      const rmUi = document.createElement("ui-button");
      const rmBtn = document.createElement("button");
      rmBtn.type = "button";
      rmBtn.setAttribute("aria-label", `Remove ${entry.name} from bag`);
      rmBtn.textContent = "Remove";
      rmUi.append(rmBtn);
      onUiButtonAction(rmUi, () => {
        const next = loadOrderBag().filter((_, i) => i !== idx);
        saveOrderBag(next);
        renderBag();
      });

      right.append(priceSpan, rmUi);
      li.append(info, right);
      bagListEl.append(li);
    });

    if (bagTotalEl) bagTotalEl.textContent = formatCents(grandTotal);
  }

  async function placeSingleOrder(payload) {
    const res = await postJsonWithCsrf("/orders", payload);
    if (res.status === 401) {
      return { needsAuth: true, res };
    }
    return { needsAuth: false, res };
  }

  sizeEl?.addEventListener("valuechange", (ev) => {
    if (ev.detail?.value) customState.size = ev.detail.value;
    updatePricePreview();
  });
  tempEl?.addEventListener("valuechange", (ev) => {
    if (ev.detail?.value) customState.temperature = ev.detail.value;
    updatePricePreview();
  });
  milkEl?.addEventListener("valuechange", (ev) => {
    if (ev.detail?.value) customState.milk = ev.detail.value;
    updatePricePreview();
  });
  extraEl?.addEventListener("checkedchange", (ev) => {
    customState.extra_shot = Boolean(ev.detail?.value);
    updatePricePreview();
  });
  const onQtyChange = (ev) => {
    const v = Number(ev.detail?.value);
    if (Number.isFinite(v) && v >= 1) customState.quantity = Math.trunc(v);
    updatePricePreview();
  };
  qtyEl?.addEventListener("valuechange", onQtyChange);
  qtyEl?.addEventListener("valuecommit", onQtyChange);

  document.querySelectorAll("[data-customize-slug]").forEach((btnWrap) => {
    onUiButtonAction(btnWrap, () => {
      const slug = btnWrap.getAttribute("data-customize-slug");
      if (slug) openCustomizerFor(slug);
    });
  });

  onUiButtonAction(addBagBtn, () => {
    const custom = currentCustomization();
    const bag = loadOrderBag();
    bag.push({
      item: activeDrink.slug,
      name: activeDrink.name,
      base_price_cents: activeDrink.price_cents,
      ...custom,
    });
    saveOrderBag(bag);
    renderBag();
    notifySuccess(`Added ${activeDrink.name} to Order Bag`);
    if (dialogEl?.api?.close) dialogEl.api.close();
    if (drawerEl?.api?.open) drawerEl.api.open();
  });

  onUiButtonAction(orderNowBtn, async () => {
    const custom = currentCustomization();
    const payload = { item: activeDrink.slug, ...custom };
    setStatus(customizerStatus, "Sending order to the barista bar...", true);
    const { needsAuth, res } = await placeSingleOrder(payload);
    if (needsAuth) {
      const bag = loadOrderBag();
      bag.push({
        item: activeDrink.slug,
        name: activeDrink.name,
        base_price_cents: activeDrink.price_cents,
        ...custom,
      });
      saveOrderBag(bag);
      renderBag();
      setStatus(
        customizerStatus,
        "Saved to your Order Bag. Sign in to submit your order.",
        false,
      );
      window.location.href = `${localePath("/login")}?next=${encodeURIComponent(localePath("/menu"))}`;
      return;
    }
    if (!res.ok) {
      const msg = `Order rejected (${res.status}): ${res.data.error || "invalid_request"}`;
      setStatus(customizerStatus, msg, false);
      notifyError("Order failed", msg);
      return;
    }
    const order = res.data;
    notifySuccess(
      `Order #${order.order_id} placed`,
      `${order.item} (${order.formatted_total}) sent to barista queue`,
    );
    if (dialogEl?.api?.close) dialogEl.api.close();
    window.location.href = localePath("/pickup");
  });

  onUiButtonAction(bagCheckoutBtn, async () => {
    const bag = loadOrderBag();
    if (bag.length === 0) return;
    setStatus(bagStatusEl, `Placing ${bag.length} coffee order(s)...`, true);
    const placedIds = [];
    for (let i = 0; i < bag.length; i += 1) {
      const entry = bag[i];
      const { needsAuth, res } = await placeSingleOrder({
        item: entry.item,
        size: entry.size,
        temperature: entry.temperature,
        milk: entry.milk,
        extra_shot: entry.extra_shot,
        quantity: entry.quantity,
        note: entry.note || "",
      });
      if (needsAuth) {
        setStatus(
          bagStatusEl,
          "Sign in as a customer to complete checkout. Your bag is saved.",
          false,
        );
        window.location.href = `${localePath("/login")}?next=${encodeURIComponent(localePath("/menu"))}`;
        return;
      }
      if (!res.ok) {
        saveOrderBag(bag.slice(i));
        renderBag();
        const errText = `Checkout stopped (${res.status}): ${res.data.error || "error"}`;
        setStatus(bagStatusEl, errText, false);
        notifyError("Checkout failed", errText);
        return;
      }
      placedIds.push(res.data.order_id);
    }
    saveOrderBag([]);
    renderBag();
    notifySuccess(
      `Placed ${placedIds.length} order(s)`,
      `Order IDs: ${placedIds.map((id) => `#${id}`).join(", ")}`,
    );
    window.location.href = localePath("/pickup");
  });

  onUiButtonAction(bagClearBtn, () => {
    saveOrderBag([]);
    renderBag();
    notifySuccess("Order Bag cleared");
  });

  if (bootstrap.user && loadOrderBag().length > 0 && bagStatusEl) {
    setStatus(
      bagStatusEl,
      `Signed in as ${bootstrap.user}. Ready to submit your saved bag.`,
      true,
    );
  }

  renderBag();
  return { openCustomizerFor, renderBag };
}
