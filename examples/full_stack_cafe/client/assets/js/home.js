import { onUiButtonAction } from "./ui_boot.js";
import { initCafeAgent } from "./cafe_agent.js";
import { initOrderExperience } from "./order_bag.js";

window.__cafeHomeReady = true;

function initHomePage() {
  const logEl = document.getElementById("ws-log");
  const statusEl = document.getElementById("ws-status");
  const msgWrap = document.getElementById("ws-msg");
  const msgInput = document.getElementById("ws-msg-input") || msgWrap?.querySelector("input");
  const sendBtn = document.getElementById("ws-send");
  const reconnBtn = document.getElementById("ws-reconnect");
  let ws = null;

  function appendLog(line) {
    if (!logEl) return;
    logEl.textContent = (logEl.textContent ? `${logEl.textContent}\n` : "") + line;
    logEl.scrollTop = logEl.scrollHeight;
  }

  function setStatus(text, ok) {
    if (!statusEl) return;
    statusEl.textContent = text;
    statusEl.className = ok ? "badge badge-ok" : "badge badge-warn";
  }

  function connectWs() {
    try {
      if (ws && ws.readyState === WebSocket.OPEN) ws.close();
      const proto = location.protocol === "https:" ? "wss://" : "ws://";
      ws = new WebSocket(`${proto}${location.host}/ws/orders`);
      setStatus("Connecting...", false);
      ws.addEventListener("open", () => {
        setStatus("Connected (/ws/orders)", true);
        appendLog(`[open] WebSocket connected to ${proto}${location.host}/ws/orders`);
      });
      ws.addEventListener("message", (ev) => {
        appendLog(`[recv] ${ev.data}`);
      });
      ws.addEventListener("close", () => {
        setStatus("Disconnected", false);
        appendLog("[close] WebSocket closed");
      });
      ws.addEventListener("error", () => {
        setStatus("Error", false);
        appendLog("[error] WebSocket transport error");
      });
    } catch (err) {
      appendLog(`[error] ${String(err)}`);
    }
  }

  onUiButtonAction(sendBtn, () => {
    const raw = (msgWrap?.value ?? msgInput?.value ?? "").trim();
    const msg = raw || "ping-order-42";
    if (!ws || ws.readyState !== WebSocket.OPEN) {
      connectWs();
      setTimeout(() => {
        if (ws && ws.readyState === WebSocket.OPEN) {
          appendLog(`[send] ${msg}`);
          ws.send(msg);
        }
      }, 250);
      return;
    }
    appendLog(`[send] ${msg}`);
    ws.send(msg);
  });

  onUiButtonAction(reconnBtn, connectWs);

  initOrderExperience();
  initCafeAgent();
  connectWs();
}

if (document.readyState === "loading") {
  document.addEventListener("DOMContentLoaded", initHomePage);
} else {
  initHomePage();
}
