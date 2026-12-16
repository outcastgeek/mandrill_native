import { createAgent, registerTools } from "@ui-sdk/web/agent";

async function confirmWithDialog(message, signal) {
  const dialog = document.getElementById("agent-confirm-dialog");
  const desc = document.getElementById("agent-confirm-description");
  if (dialog && typeof dialog.api?.open === "function") {
    if (desc) desc.textContent = message;
    let aborted = false;
    const onAbort = () => {
      aborted = true;
      dialog.api.close();
    };
    signal?.addEventListener("abort", onAbort, { once: true });
    try {
      const result = await dialog.api.open();
      if (aborted || signal?.aborted) return false;
      return result?.returnValue === "confirm";
    } finally {
      signal?.removeEventListener("abort", onAbort);
    }
  }
  if (typeof window !== "undefined" && typeof window.confirm === "function") {
    return window.confirm(message);
  }
  return false;
}

export function initCafeAgent(options = {}) {
  const allowConfirm = options.confirmHandler || confirmWithDialog;
  const allow = async (step, ctx) => {
    if (!step.confirm) return true;
    return await allowConfirm(step.confirm, ctx?.signal);
  };
  const agent = createAgent({ allow });
  const unregister = registerTools(agent, {
    allow: () => true,
  });
  if (typeof window !== "undefined") {
    window.__cafeAgent = agent;
    window.__cafeUnregisterTools = unregister;
  }
  return { agent, unregister };
}
