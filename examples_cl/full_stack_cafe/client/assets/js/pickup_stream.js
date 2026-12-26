import { message } from "./ui_boot.js";
import { initCafeAgent } from "./cafe_agent.js";
import { LIVE_STATUS_KEYS, openDatastarSse } from "./datastar_sse.js";

window.__cafeStreamReady = true;

function initStreamPage() {
  const liveStatus = document.getElementById("pickup-board-live-status");
  const streamUrl = document.body.dataset.pickupBoardStream;
  let boardStream = null;

  function setLiveStatus(state) {
    if (!liveStatus) return;
    liveStatus.textContent = message(LIVE_STATUS_KEYS[state]);
    liveStatus.className = state === "connected" ? "badge badge-ok" : "badge";
  }

  window.addEventListener("beforeunload", () => {
    boardStream?.close();
    boardStream = null;
  });

  initCafeAgent();
  if (streamUrl) {
    boardStream = openDatastarSse({
      url: streamUrl,
      retryMs: Number(document.body.dataset.pickupRetryMs) || 0,
      fallbackFocusId: "main-content",
      onStatus: setLiveStatus,
    });
  }
}

if (document.readyState === "loading") {
  document.addEventListener("DOMContentLoaded", initStreamPage);
} else {
  initStreamPage();
}
