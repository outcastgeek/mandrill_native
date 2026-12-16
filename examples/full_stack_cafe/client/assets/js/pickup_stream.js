import "./ui_boot.js";
import { initCafeAgent } from "./cafe_agent.js";

window.__cafeStreamReady = true;

function initStreamPage() {
  initCafeAgent();
}

if (document.readyState === "loading") {
  document.addEventListener("DOMContentLoaded", initStreamPage);
} else {
  initStreamPage();
}
