import { initCafeAgent } from "./cafe_agent.js";
import { initLiveQueue } from "./live_queue.js";
import { initOrderExperience } from "./order_bag.js";

window.__cafeMenuReady = true;

function initMenuPage() {
  initOrderExperience();
  initCafeAgent();
  initLiveQueue();
}

if (document.readyState === "loading") {
  document.addEventListener("DOMContentLoaded", initMenuPage);
} else {
  initMenuPage();
}
