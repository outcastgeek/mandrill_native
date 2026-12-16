import "./ui_boot.js";
import { initCafeAgent } from "./cafe_agent.js";
import { initOrderExperience } from "./order_bag.js";

window.__cafeMenuReady = true;

function initMenuPage() {
  initOrderExperience();
  initCafeAgent();
}

if (document.readyState === "loading") {
  document.addEventListener("DOMContentLoaded", initMenuPage);
} else {
  initMenuPage();
}
