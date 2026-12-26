import "./ui_boot.js";
import { initCafeAgent } from "./cafe_agent.js";

window.__cafeAdminReady = true;

function initAdminPage() {
  initCafeAgent();
}

if (document.readyState === "loading") {
  document.addEventListener("DOMContentLoaded", initAdminPage);
} else {
  initAdminPage();
}
