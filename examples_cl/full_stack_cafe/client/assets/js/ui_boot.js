import "@ui-sdk/web/alert-dialog";
import "@ui-sdk/web/button";
import "@ui-sdk/web/dialog";
import "@ui-sdk/web/drawer";
import "@ui-sdk/web/field";
import "@ui-sdk/web/input";
import "@ui-sdk/web/number-input";
import "@ui-sdk/web/password-input";
import "@ui-sdk/web/progress";
import "@ui-sdk/web/radio";
import "@ui-sdk/web/segmented-control";
import "@ui-sdk/web/select";
import "@ui-sdk/web/switch";
import "@ui-sdk/web/tabs";
import "@ui-sdk/web/textarea";
import "@ui-sdk/web/toast";
import { toast } from "@ui-sdk/web/toast";

export function readPageBootstrap() {
  const el = document.getElementById("cafe-page-data");
  const fallback = {
    page: "",
    locale: document.documentElement.lang || "",
    user: "",
    item_count: 0,
  };
  if (!el || !el.textContent) return fallback;
  try {
    return { ...fallback, ...JSON.parse(el.textContent) };
  } catch {
    return fallback;
  }
}

function datasetKeyFor(prefix, key) {
  const camel = key
    .split("_")
    .filter(Boolean)
    .map((part) => part.charAt(0).toUpperCase() + part.slice(1))
    .join("");
  return prefix + camel;
}

export function message(key, vars = {}) {
  const box = document.getElementById("cafe-client-i18n");
  const attr = datasetKeyFor("msg", key);
  let text = box?.dataset?.[attr] || key;
  for (const [name, value] of Object.entries(vars)) {
    text = text.replaceAll(`__${name.toUpperCase()}__`, String(value ?? ""));
  }
  return text;
}

export function localePath(logicalPath) {
  const data = readPageBootstrap();
  const lang = data.lang || data.locale || document.documentElement.lang || "";
  const normalized = logicalPath.startsWith("/") ? logicalPath : `/${logicalPath}`;
  if (!lang) return normalized;
  if (normalized === "/") return `/${lang}`;
  return `/${lang}${normalized}`;
}

export function readMenuCatalog() {
  const el = document.getElementById("cafe-menu-data");
  if (!el || !el.textContent) return [];
  try {
    const parsed = JSON.parse(el.textContent);
    return Array.isArray(parsed) ? parsed : [];
  } catch {
    return [];
  }
}

export async function readJsonSafe(resp) {
  const ct = (resp.headers.get("content-type") || "").toLowerCase();
  if (ct.includes("application/json")) {
    try {
      return await resp.json();
    } catch {
      return { error: "" };
    }
  }
  const raw = await resp.text();
  return { error: raw.trim() };
}

export function serverErrorText(data, status) {
  const code = typeof data?.error === "string" ? data.error.trim() : "";
  if (code) {
    const key = `error_${code}`;
    const translated = message(key);
    if (translated !== key) return translated;
  }
  return message("client_request_failed", { status });
}

function csrfStorageKey(url, method = "POST") {
  const m = String(method || "POST").toUpperCase();
  const u = String(url || "");
  return u ? `cafe_csrf_token:${m}:${u}` : "cafe_csrf_token";
}

function clearAllCsrfTokens() {
  try {
    const keys = [];
    for (let i = 0; i < sessionStorage.length; i += 1) {
      const k = sessionStorage.key(i);
      if (k && (k === "cafe_csrf_token" || k.startsWith("cafe_csrf_token:"))) {
        keys.push(k);
      }
    }
    keys.forEach((k) => sessionStorage.removeItem(k));
  } catch {
    // Ignore storage failures.
  }
}

export function rememberCsrfToken(url, method, token) {
  if (!token) return;
  try {
    sessionStorage.setItem(csrfStorageKey(url, method), token);
  } catch {
    // Ignore storage failures.
  }
}

export async function fetchFreshCsrf(url = "", method = "POST") {
  const qs = url
    ? `?method=${encodeURIComponent(String(method || "POST").toUpperCase())}&uri=${encodeURIComponent(url)}`
    : "";
  const resp = await fetch(`/identity/csrf${qs}`, { credentials: "same-origin" });
  if (!resp.ok) return "";
  const data = await readJsonSafe(resp);
  const tok = data.csrf_token || "";
  if (tok) rememberCsrfToken(url, method, tok);
  return tok;
}

export async function ensureCsrf(url = "", method = "POST") {
  const cached = sessionStorage.getItem(csrfStorageKey(url, method));
  return cached || fetchFreshCsrf(url, method);
}

export async function postJsonWithCsrf(url, payload, allowRetry = true) {
  const tok = await ensureCsrf(url, "POST");
  const resp = await fetch(url, {
    method: "POST",
    credentials: "same-origin",
    headers: {
      "Content-Type": "application/json",
      "Accept": "application/json",
      ...(tok ? { "X-CSRF-Token": tok } : {}),
    },
    body: JSON.stringify(payload),
  });
  if (resp.status === 403 && allowRetry) {
    const fresh = await fetchFreshCsrf(url, "POST");
    if (fresh) return postJsonWithCsrf(url, payload, false);
  }
  const data = await readJsonSafe(resp);
  return { ok: resp.ok, status: resp.status, data };
}

export function formatCents(cents) {
  const value = Number(cents);
  if (!Number.isFinite(value)) return "";
  const rounded = Math.round(value);
  const sign = rounded < 0 ? "-" : "";
  const mag = Math.abs(rounded);
  const dollars = Math.floor(mag / 100);
  const rem = mag % 100;
  const centsText = `${rem < 10 ? "0" : ""}${rem}`;
  const template = message("price_template");
  const resolved = template === "price_template" ? "__DOLLARS__.__CENTS__" : template;
  return (
    sign +
    resolved
      .replaceAll("__DOLLARS__", String(dollars))
      .replaceAll("__CENTS__", centsText)
  );
}

export function notifySuccess(title, description = "") {
  try {
    toast.success(title, description ? { description } : undefined);
  } catch {
    // Toast region optional in minimal unit tests.
  }
}

export function notifyError(title, description = "") {
  try {
    toast.error(title, description ? { description } : undefined);
  } catch {
    // Toast region optional in minimal unit tests.
  }
}

export function onUiButtonAction(el, handler) {
  if (!el) return;
  el.addEventListener("action", (event) => {
    const res = handler(event);
    if (res && typeof res.then === "function" && event.detail?.waitUntil) {
      event.detail.waitUntil(res);
    }
  });
}

export async function signOutAndRedirect(redirectTo = localePath("/login")) {
  const tok = await ensureCsrf("/identity/logout", "POST").catch(() => "");
  await fetch("/identity/logout", {
    method: "POST",
    credentials: "same-origin",
    headers: tok ? { "X-CSRF-Token": tok } : {},
  });
  clearAllCsrfTokens();
  window.location.href = redirectTo;
}
