import {
  localePath,
  message,
  notifyError,
  notifySuccess,
  onUiButtonAction,
  readJsonSafe,
  rememberCsrfToken,
  serverErrorText,
  signOutAndRedirect,
} from "./ui_boot.js";
import { initCafeAgent } from "./cafe_agent.js";

window.__cafeAuthReady = true;

function resolveNextTarget(serverRedirect = "") {
  const params = new URLSearchParams(window.location.search);
  const next = params.get("next") || "";
  if (next.startsWith("/") && !next.startsWith("//")) {
    return next;
  }
  if (serverRedirect.startsWith("/") && !serverRedirect.startsWith("//")) {
    return serverRedirect;
  }
  return localePath("/pickup");
}

function setFieldValue(wrapperId, inputId, value) {
  const wrap = document.getElementById(wrapperId);
  const input = document.getElementById(inputId);
  if (wrap?.api?.setValue) {
    wrap.api.setValue(value);
  } else if (input) {
    input.value = value;
  }
}

function readFieldValue(wrapperId, inputId) {
  const wrap = document.getElementById(wrapperId);
  if (wrap?.api?.getValue) return String(wrap.api.getValue() ?? "");
  const input = document.getElementById(inputId);
  if (input && typeof input.value === "string") return input.value;
  return wrap?.value ?? "";
}

function initAuthForms() {
  const authTabs = document.getElementById("auth-tabs");
  const loginForm = document.getElementById("login-form");
  const regForm = document.getElementById("register-form");
  const loginSubmitBtn = document.getElementById("login-submit-btn");
  const regSubmitBtn = document.getElementById("reg-submit-btn");
  const logoutBtn = document.getElementById("auth-logout-btn");
  const loginStatus = document.getElementById("login-status");
  const regStatus = document.getElementById("register-status");
  const loginUsername = document.getElementById("login-username");
  const loginPassword = document.getElementById("login-password");

  function showStatus(el, msg, ok) {
    if (!el) return;
    el.textContent = msg;
    el.className = `status-msg show ${ok ? "ok" : "err"}`;
  }

  function markInvalid(input, invalid) {
    if (!input) return;
    if (invalid) input.setAttribute("aria-invalid", "true");
    else input.removeAttribute("aria-invalid");
  }

  if (loginForm) {
    loginForm.addEventListener("submit", async (ev) => {
      ev.preventDefault();
      const username = readFieldValue("login-username-wrap", "login-username").trim();
      const password = readFieldValue("login-password-wrap", "login-password");
      if (loginSubmitBtn) loginSubmitBtn.disabled = true;
      showStatus(loginStatus, message("client_auth_signing_in"), true);
      markInvalid(loginUsername, false);
      markInvalid(loginPassword, false);
      try {
        const resp = await fetch("/identity/login", {
          method: "POST",
          credentials: "same-origin",
          headers: { "Content-Type": "application/json", "Accept": "application/json" },
          body: JSON.stringify({ username, password }),
        });
        const data = await readJsonSafe(resp);
        if (!resp.ok || !data.authenticated) {
          const detail = serverErrorText(data, resp.status);
          showStatus(loginStatus, `${message("client_auth_signin_failed")}: ${detail}`, false);
          notifyError(message("client_auth_signin_failed"), detail);
          markInvalid(loginPassword, true);
          return;
        }
        rememberCsrfToken("/orders", "POST", data.csrf_token || "");
        const dest = resolveNextTarget(data.redirect || "");
        showStatus(loginStatus, message("client_auth_signed_in_redirect", { user: data.username, dest }), true);
        notifySuccess(message("client_auth_welcome_back", { user: data.username }));
        window.location.href = dest;
      } catch {
        showStatus(loginStatus, message("client_network_error"), false);
        notifyError(message("client_network_error"));
      } finally {
        if (loginSubmitBtn) loginSubmitBtn.disabled = false;
      }
    });
  }

  if (regForm) {
    regForm.addEventListener("submit", async (ev) => {
      ev.preventDefault();
      const username = readFieldValue("reg-username-wrap", "reg-username").trim();
      const password = readFieldValue("reg-password-wrap", "reg-password");
      if (regSubmitBtn) regSubmitBtn.disabled = true;
      showStatus(regStatus, message("client_auth_registering"), true);
      try {
        const resp = await fetch("/identity/register", {
          method: "POST",
          credentials: "same-origin",
          headers: { "Content-Type": "application/json", "Accept": "application/json" },
          body: JSON.stringify({ username, password }),
        });
        const data = await readJsonSafe(resp);
        if (!resp.ok || !data.registered) {
          const detail = serverErrorText(data, resp.status);
          showStatus(regStatus, `${message("client_auth_registration_failed")}: ${detail}`, false);
          notifyError(message("client_auth_registration_failed"), detail);
          return;
        }
        setFieldValue("login-username-wrap", "login-username", username);
        setFieldValue("login-password-wrap", "login-password", password);
        if (authTabs?.api?.setValue) authTabs.api.setValue("signin");
        showStatus(
          loginStatus,
          message("client_auth_created_ready", { user: data.username }),
          true,
        );
        notifySuccess(message("client_auth_account_created"), data.username);
      } catch {
        showStatus(regStatus, message("client_network_error"), false);
        notifyError(message("client_network_error"));
      } finally {
        if (regSubmitBtn) regSubmitBtn.disabled = false;
      }
    });
  }

  onUiButtonAction(logoutBtn, () => signOutAndRedirect(localePath("/login")));
  initCafeAgent();
}

if (document.readyState === "loading") {
  document.addEventListener("DOMContentLoaded", initAuthForms);
} else {
  initAuthForms();
}
