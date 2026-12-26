import { describe, expect, test, vi } from "vitest";
import { screen } from "@testing-library/dom";
import userEvent from "@testing-library/user-event";
import { createAgent, registerTools } from "@ui-sdk/web/agent";
import "../assets/js/ui_boot.js";
import { initOrderExperience, loadOrderBag } from "../assets/js/order_bag.js";
import { initCafeAgent } from "../assets/js/cafe_agent.js";
import { applyElementPatch, openDatastarSse } from "../assets/js/datastar_sse.js";
import { initLiveQueue } from "../assets/js/live_queue.js";

let allowConfirm = false;
const sharedAgent = createAgent({
  allow: (step) => (!step.confirm ? true : allowConfirm),
});

const SAMPLE_MENU = [
  {
    slug: "espresso",
    name: "Espresso",
    description: "Double shot",
    price_cents: 350,
    formatted_price: "$3.50",
  },
  {
    slug: "oat-cortado",
    name: "Oat Cortado",
    description: "Velvety oat milk",
    price_cents: 475,
    formatted_price: "$4.75",
  },
];

function mountOrderSurface() {
  document.body.innerHTML = `
    <script type="application/json" id="cafe-page-data">
      ${JSON.stringify({ page: "menu", locale: "en-US", user: "alice_barista", item_count: 2 })}
    </script>
    <script type="application/json" id="cafe-menu-data">
      ${JSON.stringify(SAMPLE_MENU)}
    </script>
    <nav>
      <ui-drawer-trigger for="order-bag-drawer">
        <button type="button">Order Bag (<span id="nav-bag-count">0</span>)</button>
      </ui-drawer-trigger>
    </nav>
    <main>
      <ui-button data-customize-slug="oat-cortado">
        <button type="button">Order Oat Cortado</button>
      </ui-button>
    </main>
    <ui-dialog id="drink-customizer-dialog" aria-label="Drink Customizer">
      <ui-dialog-backdrop hidden></ui-dialog-backdrop>
      <ui-dialog-content hidden>
        <ui-dialog-title id="customizer-title">Customize Drink</ui-dialog-title>
        <ui-dialog-description id="customizer-desc">Configure your drink.</ui-dialog-description>
        <ui-field>
          <ui-field-label>Size</ui-field-label>
          <ui-segmented-control id="customizer-size" default-value="medium">
            <ui-segmented-control-indicator></ui-segmented-control-indicator>
            <ui-segmented-control-item value="small">Small</ui-segmented-control-item>
            <ui-segmented-control-item value="medium">Medium</ui-segmented-control-item>
            <ui-segmented-control-item value="large">Large</ui-segmented-control-item>
          </ui-segmented-control>
        </ui-field>
        <ui-field>
          <ui-field-label>Temperature</ui-field-label>
          <ui-radio-group id="customizer-temp" default-value="hot">
            <label><ui-radio value="hot"><ui-radio-indicator></ui-radio-indicator></ui-radio> Hot</label>
            <label><ui-radio value="iced"><ui-radio-indicator></ui-radio-indicator></ui-radio> Iced</label>
          </ui-radio-group>
        </ui-field>
        <ui-field>
          <ui-field-label>Milk</ui-field-label>
          <ui-select id="customizer-milk" default-value="whole">
            <ui-select-trigger><button type="button"><ui-select-value></ui-select-value></button></ui-select-trigger>
            <ui-select-content hidden>
              <ui-select-item value="whole">Whole Milk</ui-select-item>
              <ui-select-item value="oat">Oat Milk</ui-select-item>
            </ui-select-content>
          </ui-select>
        </ui-field>
        <ui-field>
          <ui-field-label>Extra Espresso Shot</ui-field-label>
          <ui-switch id="customizer-extra-shot"><ui-switch-thumb></ui-switch-thumb></ui-switch>
        </ui-field>
        <ui-field>
          <ui-number-input id="customizer-qty" default-value="1" min="1" max="10">
            <ui-field-label>Quantity</ui-field-label>
            <ui-number-input-group>
              <ui-number-input-decrement><button type="button" aria-label="Decrease quantity">-</button></ui-number-input-decrement>
              <ui-number-input-control><input aria-label="Quantity" /></ui-number-input-control>
              <ui-number-input-increment><button type="button" aria-label="Increase quantity">+</button></ui-number-input-increment>
            </ui-number-input-group>
          </ui-number-input>
        </ui-field>
        <ui-field>
          <ui-field-label>Barista Note</ui-field-label>
          <ui-textarea id="customizer-note"><textarea></textarea></ui-textarea>
        </ui-field>
        <strong id="customizer-price-preview"></strong>
        <div id="customizer-status" class="status-msg"></div>
        <ui-dialog-close><button type="button">Cancel</button></ui-dialog-close>
        <ui-button id="customizer-add-btn"><button type="button">Add to Order Bag</button></ui-button>
        <ui-button id="customizer-order-now-btn" data-agent-confirm="Place this coffee order now?">
          <button type="button">Place Order Now</button>
        </ui-button>
      </ui-dialog-content>
    </ui-dialog>
    <ui-drawer id="order-bag-drawer" aria-label="Order Bag">
      <ui-drawer-backdrop hidden></ui-drawer-backdrop>
      <ui-drawer-content hidden>
        <ui-drawer-title>Order Bag</ui-drawer-title>
        <p id="bag-empty-msg">Empty</p>
        <ul id="bag-items-list"></ul>
        <strong id="bag-total-value">$0.00</strong>
        <div id="bag-status" class="status-msg"></div>
        <ui-drawer-close><button type="button">Close</button></ui-drawer-close>
        <ui-button id="bag-clear-btn"><button type="button">Clear Bag</button></ui-button>
        <ui-button id="bag-checkout-btn" disabled data-agent-confirm="Submit Order Bag?">
          <button type="button">Checkout Bag</button>
        </ui-button>
      </ui-drawer-content>
    </ui-drawer>
    <ui-toast-region data-agent-hidden>
      <template>
        <ui-toast>
          <ui-toast-title></ui-toast-title>
          <ui-toast-description></ui-toast-description>
        </ui-toast>
      </template>
    </ui-toast-region>
    <div id="cafe-client-i18n" hidden
      data-msg-price-template="$__DOLLARS__.__CENTS__"
      data-msg-client-customizer-title-for="Customize __DRINK__"
      data-msg-client-customizer-base-price="__DESCRIPTION__ Base price __PRICE__."
      data-msg-client-price-each-total="__UNIT__ each · Total __TOTAL__"
      data-msg-client-bag-remove-aria="Remove __DRINK__ from bag"
      data-msg-client-bag-meta="__SIZE__ · __TEMP__ · __MILK____SHOT____NOTE__"
      data-msg-client-bag-remove-btn="Remove"
      data-msg-client-bag-shot-suffix=" · +shot"
      data-msg-client-bag-note-suffix=" · &quot;__NOTE__&quot;"
      data-msg-client-bag-ready-user="Signed in as __USER__. Ready to submit your saved bag."
    ></div>
  `;
}

async function tick() {
  await new Promise((r) => setTimeout(r, 0));
}

describe("Full-Stack Cafe @ui-sdk/web integration", () => {
  test("Drink customizer recalculates live price, toggles switch via keyboard, and persists to Order Bag", async () => {
    mountOrderSurface();
    const user = userEvent.setup();
    initOrderExperience();
    await tick();

    const orderBtn = screen.getByRole("button", { name: "Order Oat Cortado" });
    expect(orderBtn.getAttribute("aria-disabled")).toBeNull();
    await user.click(orderBtn);
    await tick();

    expect(document.getElementById("customizer-title")?.textContent).toContain("Oat Cortado");
    expect(document.getElementById("customizer-price-preview")?.textContent).toBe(
      "$5.50 each · Total $5.50",
    );

    const extraSwitch = document.getElementById("customizer-extra-shot") as HTMLElement;
    extraSwitch.focus();
    await user.keyboard(" ");
    await tick();
    expect(document.getElementById("customizer-price-preview")?.textContent).toBe(
      "$6.75 each · Total $6.75",
    );

    const addBtn = screen.getByRole("button", { name: "Add to Order Bag" });
    await user.click(addBtn);
    await tick();

    const saved = loadOrderBag();
    expect(saved).toHaveLength(1);
    expect(saved[0].item).toBe("oat-cortado");
    expect(saved[0].extra_shot).toBe(true);
    expect(document.getElementById("nav-bag-count")?.textContent).toBe("1");
    expect(document.getElementById("bag-total-value")?.textContent).toBe("$6.75");
  });

  test("Tabs switch with ArrowRight keyboard navigation", async () => {
    document.body.innerHTML = `
      <ui-tabs default-value="signin">
        <ui-tabs-list aria-label="Account Access">
          <ui-tabs-tab value="signin"><button type="button">Sign In</button></ui-tabs-tab>
          <ui-tabs-tab value="register"><button type="button">Register Customer</button></ui-tabs-tab>
        </ui-tabs-list>
        <ui-tabs-panel value="signin">Sign in body</ui-tabs-panel>
        <ui-tabs-panel value="register">Register body</ui-tabs-panel>
      </ui-tabs>
    `;
    const user = userEvent.setup();
    await tick();

    const signinTab = screen.getByRole("tab", { name: "Sign In" });
    signinTab.focus();
    await user.keyboard("{ArrowRight}");
    await tick();

    const registerTab = screen.getByRole("tab", { name: "Register Customer" });
    expect(registerTab.getAttribute("aria-selected")).toBe("true");
  });

  test("Agent snapshot labels every control, hides toast region, mutates drink options, and enforces data-agent-confirm", async () => {
    mountOrderSurface();
    initOrderExperience();
    await tick();

    const fetchSpy = vi.spyOn(globalThis, "fetch").mockResolvedValue(
      new Response(JSON.stringify({ order_id: 9, item: "oat-cortado", formatted_total: "$7.50" }), {
        status: 201,
        headers: { "Content-Type": "application/json" },
      }),
    );
    sessionStorage.setItem("cafe_csrf_token:POST:/orders", "test-csrf-token");
    allowConfirm = false;

    try {
      const components = sharedAgent
        .snapshot()
        .filter((entry) => !entry.offPage && entry.component !== "more");
      for (const entry of components) {
        expect(entry.label, `${entry.component} ${entry.ref} has no label`).toBeTruthy();
      }
      const labels = components.map((entry) => entry.label);
      expect(labels).toContain("Order Oat Cortado");
      expect(JSON.stringify(components)).not.toContain("toast");

      const openRes = await sharedAgent.act({
        steps: [{ ref: "Order Oat Cortado", action: "press" }],
      });
      expect(openRes.ok, openRes.error?.message).toBe(true);
      await tick();

      const customizeRes = await sharedAgent.act({
        steps: [
          { ref: "Size", action: "setValue", args: ["Large"] },
          { ref: "Extra Espresso Shot", action: "setChecked", args: [true] },
        ],
      });
      expect(customizeRes.ok, customizeRes.error?.message).toBe(true);
      await tick();
      expect(document.getElementById("customizer-price-preview")?.textContent).toBe(
        "$7.50 each · Total $7.50",
      );

      const denied = await sharedAgent.act({
        steps: [{ ref: "Place Order Now", action: "press" }],
      });
      expect(denied.ok).toBe(false);
      expect(fetchSpy).not.toHaveBeenCalled();

      allowConfirm = true;
      const allowed = await sharedAgent.act({
        steps: [{ ref: "Place Order Now", action: "press" }],
      });
      expect(allowed.ok, allowed.error?.message).toBe(true);
      await tick();
      expect(fetchSpy).toHaveBeenCalledWith(
        "/orders",
        expect.objectContaining({ method: "POST" }),
      );
    } finally {
      fetchSpy.mockRestore();
    }
  });

  test("WebMCP registerTools binds snapshot/act/query tools on document.modelContext", async () => {
    mountOrderSurface();
    initOrderExperience();
    await tick();

    const tools = new Map<string, { execute: (input: object) => Promise<unknown> }>();
    Object.assign(document, {
      modelContext: {
        registerTool: async (tool: {
          name: string;
          execute: (input: object) => Promise<unknown>;
        }) => {
          tools.set(tool.name, tool);
        },
        unregisterTool: (name: string) => {
          tools.delete(name);
        },
      },
    });

    const unregister = registerTools(sharedAgent, { allow: () => true });
    await tick();

    expect(tools.has("snapshot")).toBe(true);
    const snapResult = await tools.get("snapshot")!.execute({});
    expect(Array.isArray(snapResult)).toBe(true);
    unregister();
  });

  test("Cafe agent allow hook enforces data-agent-confirm for registered WebMCP actions", async () => {
    mountOrderSurface();
    initOrderExperience();
    await tick();
    const fetchSpy = vi.spyOn(globalThis, "fetch").mockResolvedValue(
      new Response(JSON.stringify({ order_id: 11, item: "oat-cortado", formatted_total: "$5.50" }), {
        status: 201,
        headers: { "Content-Type": "application/json" },
      }),
    );
    const { agent, unregister } = initCafeAgent({ confirmHandler: async () => false });
    try {
      const openRes = await agent.act({ steps: [{ ref: "Order Oat Cortado", action: "press" }] });
      expect(openRes.ok, openRes.error?.message).toBe(true);
      await tick();
      const denied = await agent.act({ steps: [{ ref: "Place Order Now", action: "press" }] });
      expect(denied.ok).toBe(false);
      expect(fetchSpy).not.toHaveBeenCalled();
    } finally {
      unregister();
      fetchSpy.mockRestore();
    }
  });

  test("Datastar SSE element patches replace order cards and preserve focus or fall back to the status region", () => {
    document.body.innerHTML = `
      <main>
        <section id="pickup-orders" tabindex="-1">
          <div id="pickup-orders-body">
            <ul id="orders-list" class="order-list">
              <li class="order-card" data-order-id="7">
                <span class="status-pill status-preparing">Preparing</span>
                <ui-button data-cancel-order-id="7"><button type="button">Cancel order #7</button></ui-button>
              </li>
            </ul>
          </div>
        </section>
      </main>
    `;
    const oldButton = document.querySelector("[data-cancel-order-id='7'] button") as HTMLButtonElement;
    oldButton.focus();
    expect(document.activeElement).toBe(oldButton);

    applyElementPatch(
      `selector #pickup-orders-body\nelements <div id="pickup-orders-body"><ul id="orders-list" class="order-list"><li class="order-card" data-order-id="7"><span class="status-pill status-ready">Ready</span><ui-button data-cancel-order-id="7"><button type="button">Cancel order #7</button></ui-button></li></ul></div>`,
      { fallbackFocusId: "pickup-orders" },
    );
    expect(document.querySelector(".status-pill")?.textContent).toBe("Ready");
    const restoredButton = document.querySelector("[data-cancel-order-id='7'] button") as HTMLButtonElement;
    expect(restoredButton).not.toBe(oldButton);
    expect(document.activeElement).toBe(restoredButton);

    applyElementPatch(
      `selector #pickup-orders-body\nelements <div id="pickup-orders-body"><div class="empty-state">No orders</div></div>`,
      { fallbackFocusId: "pickup-orders" },
    );
    expect(document.querySelector(".empty-state")?.textContent).toBe("No orders");
    expect(document.activeElement).toBe(document.getElementById("pickup-orders"));
  });

  test("openDatastarSse applies element patches, updates connection status, and closes cleanly", () => {
    document.body.innerHTML = `
      <div id="pickup-orders-body"><p>Waiting</p></div>
    `;
    const sources: Array<{
      url: string;
      listeners: Map<string, Array<(event: { data?: string }) => void>>;
      closed: boolean;
    }> = [];
    class FakeEventSource {
      url: string;
      listeners = new Map<string, Array<(event: { data?: string }) => void>>();
      closed = false;
      constructor(url: string) {
        this.url = url;
        sources.push(this);
      }
      addEventListener(type: string, fn: (event: { data?: string }) => void) {
        const list = this.listeners.get(type) ?? [];
        list.push(fn);
        this.listeners.set(type, list);
      }
      emit(type: string, data?: string) {
        for (const fn of this.listeners.get(type) ?? []) fn({ data });
      }
      close() {
        this.closed = true;
      }
    }
    vi.stubGlobal("EventSource", FakeEventSource);
    const statuses: string[] = [];
    try {
      const stream = openDatastarSse({
        url: "/en-US/pickup/orders/stream",
        retryMs: 3000,
        fallbackFocusId: "pickup-orders-body",
        onStatus: (state) => statuses.push(state),
      });
      expect(sources).toHaveLength(1);
      expect(sources[0].url).toBe("/en-US/pickup/orders/stream");
      sources[0].emit("open");
      const patch = `selector #pickup-orders-body\nelements <div id="pickup-orders-body"><p>Ready</p></div>`;
      sources[0].emit("datastar-patch-elements", patch);
      const appliedParagraph = document.querySelector("#pickup-orders-body p");
      expect(appliedParagraph?.textContent).toBe("Ready");
      sources[0].emit("datastar-patch-elements", patch);
      expect(document.querySelector("#pickup-orders-body p")).toBe(appliedParagraph);
      sources[0].emit("datastar-patch-signals", `signals {"version":2}`);
      expect(statuses).toEqual(["connecting", "connected"]);
      stream.close();
      expect(sources[0].closed).toBe(true);
    } finally {
      vi.unstubAllGlobals();
    }
  });
  test("initLiveQueue keeps updating the current queue element after an SSE patch replaces it", () => {
    document.body.innerHTML = `
      <div id="cafe-client-i18n" hidden
        data-msg-client-queue-status-zero="No wait right now"
        data-msg-client-queue-status-one="__COUNT__ drink in the queue"
        data-msg-client-queue-status-other="__COUNT__ drinks in the queue"
        data-msg-client-queue-status-connecting="Checking the pickup queue..."
        data-msg-client-queue-status-offline="Pickup queue updates unavailable"
      ></div>
      <div class="queue-widget">
        <strong id="live-queue-status" class="queue-status-value" role="status" aria-live="polite"
          data-ws-url="/ws/pickup-queue" data-ws-request="queue-status" data-refresh-ms="0">No wait right now</strong>
      </div>
    `;
    class FakeWebSocket {
      static OPEN = 1;
      static instances: FakeWebSocket[] = [];
      readyState = 0;
      listeners = new Map<string, Array<(event?: { data?: string }) => void>>();
      sent: string[] = [];
      constructor(public url: string) {
        FakeWebSocket.instances.push(this);
      }
      addEventListener(type: string, fn: (event?: { data?: string }) => void) {
        const list = this.listeners.get(type) ?? [];
        list.push(fn);
        this.listeners.set(type, list);
      }
      emit(type: string, event: { data?: string } = {}) {
        for (const fn of this.listeners.get(type) ?? []) fn(event);
      }
      send(data: string) {
        this.sent.push(data);
      }
      close() {
        this.readyState = 3;
        this.emit("close");
      }
    }
    vi.stubGlobal("WebSocket", FakeWebSocket);
    try {
      initLiveQueue();
      const socket = FakeWebSocket.instances[0];
      expect(socket.url.endsWith("/ws/pickup-queue")).toBe(true);
      socket.readyState = FakeWebSocket.OPEN;
      socket.emit("open");
      expect(socket.sent).toContain("queue-status");

      applyElementPatch(
        `selector #live-queue-status\nelements <strong id="live-queue-status" class="queue-status-value" role="status" aria-live="polite" data-ws-url="/ws/pickup-queue" data-ws-request="queue-status" data-refresh-ms="0">No wait right now</strong>`,
      );
      const replaced = document.getElementById("live-queue-status");
      socket.emit("message", { data: JSON.stringify({ type: "queue_status", open_orders: 2 }) });
      expect(document.getElementById("live-queue-status")).toBe(replaced);
      expect(replaced?.textContent).toBe("2 drinks in the queue");
      window.dispatchEvent(new Event("beforeunload"));
    } finally {
      vi.unstubAllGlobals();
    }
  });
});
