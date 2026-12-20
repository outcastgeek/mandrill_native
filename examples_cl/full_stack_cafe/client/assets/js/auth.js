import {
  localePath,
  notifyError,
  notifySuccess,
  onUiButtonAction,
  readJsonSafe,
  signOutAndRedirect,
} from "./ui_boot.js";
import { initCafeAgent } from "./cafe_agent.js";

window.__cafeAuthReady = true;

function resolveNextTarget() {
  const params = new URLSearchParams(window.location.search);
  const next = params.get("next") || "";
  if (next.startsWith("/") && !next.startsWith("//")) {
    return next;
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
  const fillBtn = document.getElementById("fill-demo-btn");
  const logoutBtn = document.getElementById("auth-logout-btn");
  const loginStatus = document.getElementById("login-status");
  const regStatus = document.getElementById("register-status");

  function showStatus(el, msg, ok) {
    if (!el) return;
    el.textContent = msg;
    el.className = `status-msg show ${ok ? "ok" : "err"}`;
  }

  onUiButtonAction(fillBtn, () => {
    setFieldValue("login-username-wrap", "login-username", "cafe_operator");
    setFieldValue("login-password-wrap", "login-password", "CafeOperator-2026!");
    showStatus(
      loginStatus,
      "Filled demo operator credentials. Click Sign In to authenticate.",
      true,
    );
  });

  if (loginForm) {
    loginForm.addEventListener("submit", async (ev) => {
      ev.preventDefault();
      const username = readFieldValue("login-username-wrap", "login-username").trim();
      const password = readFieldValue("login-password-wrap", "login-password");
      if (loginSubmitBtn) loginSubmitBtn.disabled = true;
      showStatus(loginStatus, "Signing in...", true);
      try {
        const resp = await fetch("/identity/login", {
          method: "POST",
          credentials: "same-origin",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ username, password }),
        });
        const data = await readJsonSafe(resp);
        if (!resp.ok || !data.authenticated) {
          const msg = `Sign-in failed (${resp.status}): ${data.error || "invalid credentials"}`;
          showStatus(loginStatus, msg, false);
          notifyError("Sign-in failed", data.error || "Invalid credentials");
          return;
        }
        if (data.csrf_token) {
          sessionStorage.setItem("cafe_csrf_token", data.csrf_token);
        }
        const dest = resolveNextTarget();
        showStatus(
          loginStatus,
          `Signed in as ${data.username}! Redirecting to ${dest}...`,
          true,
        );
        notifySuccess(`Welcome back, ${data.username}`);
        setTimeout(() => {
          window.location.href = dest;
        }, 450);
      } catch (err) {
        showStatus(loginStatus, `Network error: ${String(err)}`, false);
        notifyError("Network error", String(err));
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
      showStatus(regStatus, "Registering customer account...", true);
      try {
        const resp = await fetch("/identity/register", {
          method: "POST",
          credentials: "same-origin",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ username, password }),
        });
        const data = await readJsonSafe(resp);
        if (!resp.ok || !data.registered) {
          const msg = `Registration failed (${resp.status}): ${data.error || "error"}`;
          showStatus(regStatus, msg, false);
          notifyError("Registration failed", data.error || "error");
          return;
        }
        setFieldValue("login-username-wrap", "login-username", username);
        setFieldValue("login-password-wrap", "login-password", password);
        if (authTabs?.api?.setValue) authTabs.api.setValue("signin");
        showStatus(
          loginStatus,
          `Created ${data.username} (${data.role})! Credentials ready to Sign In.`,
          true,
        );
        notifySuccess("Account created", `Ready to sign in as ${data.username}`);
      } catch (err) {
        showStatus(regStatus, `Network error: ${String(err)}`, false);
        notifyError("Network error", String(err));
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
