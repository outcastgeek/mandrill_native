import { createAgent, registerTools, type AgentAction } from "@ui-sdk/web/agent";
import type { UiAlertDialogElement } from "@ui-sdk/web";

export type CmsAgent = ReturnType<typeof createAgent>;

export type CmsConfirmHandler = (
  message: string,
  signal?: AbortSignal,
) => boolean | Promise<boolean>;

export type CmsAgentOptions = {
  confirmHandler?: CmsConfirmHandler;
};

declare global {
  interface Window {
    __cmsAgent?: CmsAgent;
    __cmsUnregisterTools?: () => void;
  }
}

async function confirmWithDialog(
  message: string,
  signal?: AbortSignal,
): Promise<boolean> {
  const dialog = document.getElementById(
    "agent-confirm-dialog",
  ) as UiAlertDialogElement | null;
  const desc = document.getElementById("agent-confirm-description");
  if (dialog && typeof dialog.api?.open === "function") {
    if (signal?.aborted) return false;
    if (desc) desc.textContent = message;
    let aborted = false;
    const onAbort = () => {
      aborted = true;
      dialog.api.close();
    };
    signal?.addEventListener("abort", onAbort, { once: true });
    try {
      const result = await dialog.api.open({ signal });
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

export function initCmsAgent(options: CmsAgentOptions = {}) {
  const allowConfirm = options.confirmHandler ?? confirmWithDialog;
  const allow = async (
    step: AgentAction,
    ctx?: { signal: AbortSignal },
  ): Promise<boolean> => {
    if (!step.confirm) return true;
    return await allowConfirm(step.confirm, ctx?.signal);
  };
  const agent = createAgent({ allow });
  // Confirmations are already enforced by the bridge's allow callback above.
  const unregister = registerTools(agent, {
    allow: () => true,
  });
  if (typeof window !== "undefined") {
    window.__cmsAgent = agent;
    window.__cmsUnregisterTools = unregister;
  }
  return { agent, unregister };
}
