import { message } from "./ui_boot.js";

export function initLiveQueue() {
  function currentEl() {
    return document.getElementById("live-queue-status");
  }

  const initialEl = currentEl();
  if (!initialEl) return;

  const wsPath = initialEl.dataset.wsUrl || "";
  const request = initialEl.dataset.wsRequest || "";
  const refreshMs = Number(initialEl.dataset.refreshMs) || 0;
  if (!wsPath || !request) return;

  const proto = location.protocol === "https:" ? "wss://" : "ws://";
  const wsUrl = `${proto}${location.host}${wsPath}`;
  let socket = null;
  let interval = null;
  let retryTimer = null;
  let stopped = false;

  function setStatusText(text) {
    const el = currentEl();
    if (el) el.textContent = text;
  }

  function showCount(count) {
    if (count === 1) {
      setStatusText(message("client_queue_status_one", { count }));
    } else if (count > 1) {
      setStatusText(message("client_queue_status_other", { count }));
    } else {
      setStatusText(message("client_queue_status_zero"));
    }
  }

  function requestStatus() {
    if (socket && socket.readyState === WebSocket.OPEN) {
      socket.send(request);
    }
  }

  function scheduleRetry() {
    if (stopped || retryTimer) return;
    if (refreshMs <= 0) return;
    retryTimer = setTimeout(() => {
      retryTimer = null;
      connect();
    }, refreshMs);
  }

  function connect() {
    if (stopped) return;
    setStatusText(message("client_queue_status_connecting"));
    try {
      socket = new WebSocket(wsUrl);
    } catch {
      setStatusText(message("client_queue_status_offline"));
      scheduleRetry();
      return;
    }
    socket.addEventListener("open", requestStatus);
    socket.addEventListener("message", (event) => {
      try {
        const data = JSON.parse(String(event.data));
        if (data && data.type === "queue_status" && Number.isFinite(Number(data.open_orders))) {
          showCount(Number(data.open_orders));
        }
      } catch {
        // Ignore malformed status frames.
      }
    });
    socket.addEventListener("close", () => {
      socket = null;
      setStatusText(message("client_queue_status_offline"));
      scheduleRetry();
    });
    socket.addEventListener("error", () => {
      if (socket) socket.close();
    });
  }

  function stop() {
    stopped = true;
    if (interval) clearInterval(interval);
    if (retryTimer) clearTimeout(retryTimer);
    if (socket) socket.close();
  }

  document.addEventListener("visibilitychange", () => {
    if (!document.hidden) requestStatus();
  });
  if (refreshMs > 0) interval = setInterval(requestStatus, refreshMs);
  window.addEventListener("beforeunload", stop, { once: true });
  connect();
}
