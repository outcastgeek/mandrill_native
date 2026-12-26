import {
  formatCents,
  localePath,
  message,
  notifyError,
  notifySuccess,
  onUiButtonAction,
  postJsonWithCsrf,
  readMenuCatalog,
  readPageBootstrap,
  serverErrorText,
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
  try {
    sessionStorage.setItem(BAG_STORAGE_KEY, JSON.stringify(items));
  } catch {
    // Storage may be unavailable in privacy modes.
  }
}

function selectedLabel(control, value) {
  if (!control) return value;
  try {
    const item = control.querySelector(`[value="${CSS.escape(String(value))}"]`);
    if (!item) return value;
    const label = item.closest("label") || item;
    const text = (label.textContent || "").trim();
    return text || value;
  } catch {
    return value;
  }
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
    slug: "",
    name: "",
    price_cents: 0,
    formatted_price: formatCents(0),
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
    previewEl.textContent = message("client_price_each_total", {
      unit: formatCents(unit),
      total: formatCents(total),
    });
  }

  function setStatus(el, msg, ok) {
    if (!el) return;
    el.textContent = msg;
    el.className = `status-msg show ${ok ? "ok" : "err"}`;
  }

  function openCustomizerFor(slug) {
    const found = bySlug.get(slug);
    if (found) activeDrink = found;
    if (titleEl) titleEl.textContent = message("client_customizer_title_for", { drink: activeDrink.name });
    if (descEl) {
      descEl.textContent = message("client_customizer_base_price", {
        description: activeDrink.description || "",
        price: formatCents(activeDrink.price_cents),
      });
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
    const focusedIndex = Number(document.activeElement?.dataset?.bagRemoveIndex);
    bagListEl.replaceChildren();
    if (bag.length === 0) {
      if (bagEmptyEl) bagEmptyEl.hidden = false;
      if (bagTotalEl) bagTotalEl.textContent = formatCents(0);
      if (bagCheckoutBtn) bagCheckoutBtn.disabled = true;
      if (bagClearBtn) bagClearBtn.disabled = true;
      return;
    }
    if (bagEmptyEl) bagEmptyEl.hidden = true;
    if (bagCheckoutBtn) bagCheckoutBtn.disabled = false;
    if (bagClearBtn) bagClearBtn.disabled = false;

    let grandTotal = 0;
    let restoredFocus = null;
    bag.forEach((entry, idx) => {
      const unit = computeClientUnitPrice(entry.base_price_cents, entry);
      const lineTotal = unit * entry.quantity;
      grandTotal += lineTotal;

      const li = document.createElement("li");
      li.className = "bag-item";

      const info = document.createElement("div");
      const strong = document.createElement("strong");
      strong.textContent = `${entry.name} ×${entry.quantity}`;
      const meta = document.createElement("div");
      meta.className = "muted";
      meta.textContent = message("client_bag_meta", {
        size: entry.size_label || entry.size,
        temp: entry.temperature_label || entry.temperature,
        milk: entry.milk_label || entry.milk,
        shot: entry.extra_shot ? message("client_bag_shot_suffix") : "",
        note: entry.note ? message("client_bag_note_suffix", { note: entry.note }) : "",
      });
      info.append(strong, meta);

      const right = document.createElement("div");
      right.className = "actions";
      const priceSpan = document.createElement("span");
      priceSpan.className = "price-pill";
      priceSpan.textContent = formatCents(lineTotal);

      const rmUi = document.createElement("ui-button");
      const rmBtn = document.createElement("button");
      rmBtn.type = "button";
      rmBtn.dataset.bagRemoveIndex = String(idx);
      rmBtn.setAttribute("aria-label", message("client_bag_remove_aria", { drink: entry.name }));
      rmBtn.textContent = message("client_bag_remove_btn");
      rmUi.append(rmBtn);
      if (idx === focusedIndex) restoredFocus = rmBtn;
      onUiButtonAction(rmUi, () => {
        const next = loadOrderBag().filter((_, i) => i !== idx);
        saveOrderBag(next);
        renderBag();
        if (!restoredFocus) {
          const nextButton = bagListEl.querySelector("[data-bag-remove-index]");
          (nextButton || bagClearBtn || bagCheckoutBtn)?.focus?.();
        }
      });

      right.append(priceSpan, rmUi);
      li.append(info, right);
      bagListEl.append(li);
    });

    if (bagTotalEl) bagTotalEl.textContent = formatCents(grandTotal);
    if (restoredFocus) restoredFocus.focus();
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
      size_label: selectedLabel(sizeEl, custom.size),
      temperature_label: selectedLabel(tempEl, custom.temperature),
      milk_label: selectedLabel(milkEl, custom.milk),
      ...custom,
    });
    saveOrderBag(bag);
    renderBag();
    notifySuccess(message("client_bag_added_title"), activeDrink.name);
    if (dialogEl?.api?.close) dialogEl.api.close();
    if (drawerEl?.api?.open) drawerEl.api.open();
  });

  onUiButtonAction(orderNowBtn, async () => {
    const custom = currentCustomization();
    const payload = { item: activeDrink.slug, ...custom };
    setStatus(customizerStatus, message("client_order_sending"), true);
    const { needsAuth, res } = await placeSingleOrder(payload);
    if (needsAuth) {
      const bag = loadOrderBag();
      bag.push({
        item: activeDrink.slug,
        name: activeDrink.name,
        base_price_cents: activeDrink.price_cents,
        size_label: selectedLabel(sizeEl, custom.size),
        temperature_label: selectedLabel(tempEl, custom.temperature),
        milk_label: selectedLabel(milkEl, custom.milk),
        ...custom,
      });
      saveOrderBag(bag);
      renderBag();
      setStatus(customizerStatus, message("client_order_saved_signin"), false);
      window.location.href = `${localePath("/login")}?next=${encodeURIComponent(localePath("/menu"))}`;
      return;
    }
    if (!res.ok) {
      const msg = serverErrorText(res.data, res.status);
      setStatus(customizerStatus, msg, false);
      notifyError(message("client_order_rejected"), msg);
      return;
    }
    const order = res.data;
    notifySuccess(
      message("client_order_placed_title", { id: order.order_id }),
      message("client_order_placed_desc", {
        item: activeDrink.name,
        total: order.formatted_total,
      }),
    );
    if (dialogEl?.api?.close) dialogEl.api.close();
    window.location.href = localePath("/pickup");
  });

  onUiButtonAction(bagCheckoutBtn, async () => {
    const bag = loadOrderBag();
    if (bag.length === 0) return;
    setStatus(bagStatusEl, message("client_bag_placing", { count: bag.length }), true);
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
        setStatus(bagStatusEl, message("client_bag_signin_needed"), false);
        window.location.href = `${localePath("/login")}?next=${encodeURIComponent(localePath("/menu"))}`;
        return;
      }
      if (!res.ok) {
        saveOrderBag(bag.slice(i));
        renderBag();
        const errText = serverErrorText(res.data, res.status);
        setStatus(bagStatusEl, errText, false);
        notifyError(message("client_bag_checkout_failed"), errText);
        return;
      }
      placedIds.push(res.data.order_id);
    }
    saveOrderBag([]);
    renderBag();
    notifySuccess(
      message("client_bag_placed_title", { count: placedIds.length }),
      message("client_bag_placed_desc", { ids: placedIds.map((id) => `#${id}`).join(", ") }),
    );
    window.location.href = localePath("/pickup");
  });

  onUiButtonAction(bagClearBtn, () => {
    saveOrderBag([]);
    renderBag();
    notifySuccess(message("client_bag_cleared"));
  });

  if (bootstrap.user && loadOrderBag().length > 0 && bagStatusEl) {
    setStatus(bagStatusEl, message("client_bag_ready_user", { user: bootstrap.user }), true);
  }

  renderBag();
  return { openCustomizerFor, renderBag };
}
