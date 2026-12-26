import { initCafeAgent } from "./cafe_agent.js";
import { initLiveQueue } from "./live_queue.js";
import { initOrderExperience } from "./order_bag.js";

window.__cafeHomeReady = true;

function initHomePage() {
  initOrderExperience();
  initCafeAgent();
  initLiveQueue();
}

if (document.readyState === "loading") {
  document.addEventListener("DOMContentLoaded", initHomePage);
} else {
  initHomePage();
}
