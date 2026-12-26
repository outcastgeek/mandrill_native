import "@ui-sdk/web/alert-dialog";
import "@ui-sdk/web/button";
import "@ui-sdk/web/checkbox";
import "@ui-sdk/web/collapsible";
import "@ui-sdk/web/date-picker";
import "@ui-sdk/web/dialog";
import "@ui-sdk/web/drawer";
import "@ui-sdk/web/field";
import "@ui-sdk/web/input";
import "@ui-sdk/web/number-input";
import "@ui-sdk/web/pagination";
import "@ui-sdk/web/password-input";
import "@ui-sdk/web/select";
import "@ui-sdk/web/separator";
import "@ui-sdk/web/switch";
import "@ui-sdk/web/tabs";
import "@ui-sdk/web/textarea";
import "@ui-sdk/web/time-input";
import "@ui-sdk/web/timeline";
import "@ui-sdk/web/toast";
import "@ui-sdk/web/token-input";
import "@ui-sdk/web/toolbar";
import "@ui-sdk/web/tree";
import {
  registerShortcut,
  toast,
  type AlertDialogEvents,
  type InputEvents,
  type SelectEvents,
  type SwitchEvents,
  type TabsEvents,
  type TreeEvents,
  type UiAlertDialogElement,
  type UiCheckboxElement,
  type UiDialogElement,
  type UiFieldElement,
  type UiInputElement,
  type UiSelectElement,
  type UiSwitchElement,
  type UiTabsElement,
  type UiTextareaElement,
  type UiTreeElement,
} from "@ui-sdk/web";
import { initCmsAgent, type CmsAgent, type CmsConfirmHandler } from "./cms_agent";
import { renderMarkdownInto } from "./markdown_preview";

export type CmsToastTone = "info" | "success" | "warning" | "error";

export type CmsWorkspaceOptions = {
  navigate?: (href: string) => void;
  initAgent?: boolean;
  confirmHandler?: CmsConfirmHandler;
};

export type CmsWorkspaceHandle = {
  agent?: CmsAgent;
  dispose: () => void;
};

export function slugify(text: string): string {
  return text
    .normalize("NFKD")
    .replace(/[\u0300-\u036f]/g, "")
    .toLowerCase()
    .replace(/[^a-z0-9]+/g, "-")
    .replace(/^-+|-+$/g, "");
}

function parseTone(value: string | undefined): CmsToastTone {
  if (
    value === "success" ||
    value === "warning" ||
    value === "error" ||
    value === "info"
  ) {
    return value;
  }
  return "info";
}

export function notifyCms(
  title: string,
  tone: CmsToastTone = "info",
  description?: string,
): string | undefined {
  const opts = description ? { description } : undefined;
  try {
    switch (tone) {
      case "success":
        return toast.success(title, opts);
      case "warning":
        return toast.warning(title, opts);
      case "error":
        return toast.error(title, opts);
      default:
        return toast.info(title, opts);
    }
  } catch {
    return undefined;
  }
}

function getOwnerDocument(root: Document | HTMLElement): Document {
  return root instanceof Document ? root : root.ownerDocument;
}

function ensureHiddenInput(form: HTMLFormElement, name: string): HTMLInputElement {
  const existing = form.querySelector<HTMLInputElement>(
    `input[type="hidden"][name="${name}"]`,
  );
  if (existing) return existing;
  const input = form.ownerDocument.createElement("input");
  input.type = "hidden";
  input.name = name;
  form.append(input);
  return input;
}

function injectCsrf(form: HTMLFormElement, doc: Document): void {
  const input = ensureHiddenInput(form, "csrf_token");
  if (input.value.trim().length > 0) return;
  const token = doc.body?.dataset.cmsCsrf?.trim();
  if (!token) return;
  input.value = token;
}

function submitForm(form: HTMLFormElement): void {
  if (typeof form.requestSubmit === "function") {
    form.requestSubmit();
  } else {
    form.submit();
  }
}

function bindSelectHidden(
  select: UiSelectElement | null,
  form: HTMLFormElement | null,
  hiddenName: string,
  cleanups: Array<() => void>,
): () => void {
  if (!select || !form) return () => {};
  const hidden = ensureHiddenInput(form, hiddenName);
  const sync = (next?: unknown) => {
    const candidate =
      next !== undefined
        ? next
        : select.value ?? select.getAttribute("default-value") ?? hidden.value;
    if (typeof candidate === "string" && candidate.length > 0) {
      hidden.value = candidate;
    }
  };
  sync();
  const onValueChange = (event: SelectEvents["valuechange"]) => {
    sync(event.detail.value);
  };
  select.addEventListener("valuechange", onValueChange);
  cleanups.push(() => select.removeEventListener("valuechange", onValueChange));
  return () => sync();
}

export function initCmsWorkspace(
  root: Document | HTMLElement = document,
  options: CmsWorkspaceOptions = {},
): CmsWorkspaceHandle {
  const doc = getOwnerDocument(root);
  const navigate =
    options.navigate ??
    ((href: string) => {
      window.location.assign(href);
    });
  const cleanups: Array<() => void> = [];

  for (const form of root.querySelectorAll<HTMLFormElement>("form")) {
    if (form.method.toLowerCase() === "post") {
      injectCsrf(form, doc);
    }
  }

  const navTree = root.querySelector<UiTreeElement>("#cms-nav-tree");
  if (navTree) {
    const onTreeAction = (event: TreeEvents["action"]) => {
      const value = event.detail.value;
      const items = Array.from(navTree.querySelectorAll<HTMLElement>("ui-tree-item"));
      const target = items.find((item) => item.getAttribute("value") === value);
      const href =
        target?.getAttribute("data-href") ??
        target
          ?.querySelector<HTMLAnchorElement>(
            ":scope > ui-tree-item-label a, :scope > a[href]",
          )
          ?.getAttribute("href");
      if (href) {
        event.detail.event?.preventDefault();
        navigate(href);
      }
    };
    navTree.addEventListener("action", onTreeAction);
    cleanups.push(() => navTree.removeEventListener("action", onTreeAction));
  }

  const newDialog = root.querySelector<UiDialogElement>("#cms-new-node-dialog");
  const newForm =
    newDialog?.querySelector<HTMLFormElement>("form") ??
    root.querySelector<HTMLFormElement>("#cms-new-node-form");
  if (newForm) {
    const syncKind = bindSelectHidden(
      newForm.querySelector<UiSelectElement>("#cms-new-kind-select"),
      newForm,
      "kind",
      cleanups,
    );
    const syncNewAcl = bindSelectHidden(
      newForm.querySelector<UiSelectElement>("#cms-new-acl-select"),
      newForm,
      "acl_preset",
      cleanups,
    );
    const titleUi =
      newForm.querySelector<UiInputElement>("#cms-new-title-input") ??
      newForm.querySelector<UiInputElement>('ui-field[name="title"] ui-input');
    const titleInput =
      titleUi?.querySelector<HTMLInputElement>("input") ??
      newForm.querySelector<HTMLInputElement>('input[name="title"]');
    const titleField = titleInput?.closest<UiFieldElement>("ui-field") ?? null;

    const slugUi =
      newForm.querySelector<UiInputElement>("#cms-new-slug-input") ??
      newForm.querySelector<UiInputElement>('ui-field[name="slug"] ui-input');
    const slugInput =
      slugUi?.querySelector<HTMLInputElement>("input") ??
      newForm.querySelector<HTMLInputElement>('input[name="slug"]');
    const slugField = slugInput?.closest<UiFieldElement>("ui-field") ?? null;

    let slugCustom = Boolean(slugInput?.value.trim());

    const applyAutoSlug = (rawTitle: string) => {
      if (titleField && rawTitle.trim().length > 0) {
        titleField.invalid = undefined;
      }
      if (!slugInput || slugCustom) return;
      const generated = slugify(rawTitle);
      if (slugUi && "value" in slugUi) {
        slugUi.value = generated;
      } else {
        slugInput.value = generated;
      }
      if (slugField && generated.length > 0) {
        slugField.invalid = undefined;
      }
    };

    if (titleUi) {
      const onTitleChange = (event: InputEvents["valuechange"]) => {
        applyAutoSlug(event.detail.value);
      };
      titleUi.addEventListener("valuechange", onTitleChange);
      cleanups.push(() => titleUi.removeEventListener("valuechange", onTitleChange));
    }
    if (titleInput) {
      const onTitleInput = () => applyAutoSlug(titleInput.value);
      titleInput.addEventListener("input", onTitleInput);
      cleanups.push(() => titleInput.removeEventListener("input", onTitleInput));
    }

    const handleSlugEdited = (nextSlug: string) => {
      slugCustom = nextSlug.trim().length > 0;
      if (slugField && slugCustom) {
        slugField.invalid = undefined;
      }
    };
    if (slugUi) {
      const onSlugChange = (event: InputEvents["valuechange"]) => {
        handleSlugEdited(event.detail.value);
      };
      slugUi.addEventListener("valuechange", onSlugChange);
      cleanups.push(() => slugUi.removeEventListener("valuechange", onSlugChange));
    }
    if (slugInput) {
      const onSlugInput = () => handleSlugEdited(slugInput.value);
      slugInput.addEventListener("input", onSlugInput);
      cleanups.push(() => slugInput.removeEventListener("input", onSlugInput));
    }

    const onNewSubmit = (event: SubmitEvent) => {
      syncKind();
      syncNewAcl();
      injectCsrf(newForm, doc);
      const missingTitle = titleInput ? titleInput.value.trim().length === 0 : false;
      const missingSlug = slugInput ? slugInput.value.trim().length === 0 : false;
      if (missingTitle || missingSlug) {
        event.preventDefault();
        if (titleField && missingTitle) titleField.invalid = true;
        if (slugField && missingSlug) slugField.invalid = true;
        if (missingTitle) titleInput?.focus();
        else slugInput?.focus();
      }
    };
    newForm.addEventListener("submit", onNewSubmit);
    cleanups.push(() => newForm.removeEventListener("submit", onNewSubmit));
  }

  const editForm = root.querySelector<HTMLFormElement>("#cms-edit-form");
  const editorTabs = root.querySelector<UiTabsElement>("#cms-editor-tabs");
  const bodyUi = root.querySelector<UiTextareaElement>("#cms-edit-body");
  const bodyTextarea = bodyUi?.querySelector<HTMLTextAreaElement>("textarea") ?? null;
  const previewArticle = root.querySelector<HTMLElement>("#cms-markdown-preview");

  if (previewArticle && (bodyUi || bodyTextarea)) {
    let lastRendered: string | null = null;
    const syncPreview = (force = false) => {
      const source = bodyTextarea?.value ?? bodyUi?.value ?? "";
      if (!force && source === lastRendered) return;
      lastRendered = source;
      renderMarkdownInto(previewArticle, source);
    };
    syncPreview(true);
    if (bodyUi) {
      const onBodyChange = (event: InputEvents["valuechange"]) => {
        const next = event.detail.value;
        if (next !== lastRendered) {
          lastRendered = next;
          renderMarkdownInto(previewArticle, next);
        }
      };
      bodyUi.addEventListener("valuechange", onBodyChange);
      cleanups.push(() => bodyUi.removeEventListener("valuechange", onBodyChange));
    }
    if (bodyTextarea) {
      const onBodyInput = () => syncPreview();
      bodyTextarea.addEventListener("input", onBodyInput);
      cleanups.push(() => bodyTextarea.removeEventListener("input", onBodyInput));
    }
    if (editorTabs) {
      const onTabChange = (event: TabsEvents["valuechange"]) => {
        if (event.detail.value === "preview") {
          syncPreview(true);
        }
      };
      editorTabs.addEventListener("valuechange", onTabChange);
      cleanups.push(() => editorTabs.removeEventListener("valuechange", onTabChange));
    }
  }

  const publishedSwitch = root.querySelector<UiSwitchElement>("#cms-published-switch");
  const publishedForm =
    editForm ?? publishedSwitch?.closest<HTMLFormElement>("form") ?? null;
  if (publishedSwitch && publishedForm) {
    const publishedHidden = ensureHiddenInput(publishedForm, "published");
    const initialChecked =
      typeof publishedSwitch.checked === "boolean"
        ? publishedSwitch.checked
        : publishedSwitch.hasAttribute("default-checked") ||
          publishedSwitch.hasAttribute("checked");
    publishedHidden.value = initialChecked ? "1" : "0";
    const onPublishedChange = (event: SwitchEvents["checkedchange"]) => {
      publishedHidden.value = event.detail.value ? "1" : "0";
    };
    publishedSwitch.addEventListener("checkedchange", onPublishedChange);
    cleanups.push(() =>
      publishedSwitch.removeEventListener("checkedchange", onPublishedChange),
    );
  }

  const aclSelect = root.querySelector<UiSelectElement>("#cms-acl-select");
  const syncEditAcl = bindSelectHidden(
    aclSelect,
    editForm ?? aclSelect?.closest<HTMLFormElement>("form") ?? null,
    "acl_preset",
    cleanups,
  );

  if (editForm) {
    const onEditSubmit = () => {
      syncEditAcl();
      injectCsrf(editForm, doc);
      if (publishedSwitch) {
        ensureHiddenInput(editForm, "published").value = publishedSwitch.checked
          ? "1"
          : "0";
      }
    };
    editForm.addEventListener("submit", onEditSubmit);
    cleanups.push(() => editForm.removeEventListener("submit", onEditSubmit));

    const unregisterSave = registerShortcut(
      "mod+s",
      () => {
        submitForm(editForm);
      },
      {
        layer: editForm,
        allowInInput: "modifier",
        description: "Save wiki revision",
      },
    );
    cleanups.push(unregisterSave);
  }

  const deleteDialog = root.querySelector<UiAlertDialogElement>("#cms-delete-dialog");
  const deleteForm = root.querySelector<HTMLFormElement>("#cms-delete-form");
  if (deleteDialog && deleteForm) {
    const onDeleteOpenChange = (event: AlertDialogEvents["openchange"]) => {
      if (!event.detail.value && event.detail.returnValue === "confirm") {
        injectCsrf(deleteForm, doc);
        submitForm(deleteForm);
      }
    };
    deleteDialog.addEventListener("openchange", onDeleteOpenChange);
    cleanups.push(() =>
      deleteDialog.removeEventListener("openchange", onDeleteOpenChange),
    );
  }

  for (const cmsDeleteForm of root.querySelectorAll<HTMLFormElement>(
    'form[data-cms-part="delete-form"]',
  )) {
    const confirmDialog = cmsDeleteForm.querySelector<UiAlertDialogElement>(
      'ui-alert-dialog[data-cms-part="delete-confirm-dialog"]',
    );
    if (!confirmDialog) continue;
    let submitted = false;
    const onFormSubmit = () => {
      submitted = true;
    };
    const onConfirmOpenChange = (event: AlertDialogEvents["openchange"]) => {
      if (event.detail.value) {
        submitted = false;
        return;
      }
      if (event.detail.returnValue === "confirm" && !submitted) {
        submitted = true;
        submitForm(cmsDeleteForm);
      }
    };
    cmsDeleteForm.addEventListener("submit", onFormSubmit);
    confirmDialog.addEventListener("openchange", onConfirmOpenChange);
    cleanups.push(() => {
      cmsDeleteForm.removeEventListener("submit", onFormSubmit);
      confirmDialog.removeEventListener("openchange", onConfirmOpenChange);
    });
  }

  for (const resourceForm of root.querySelectorAll<HTMLFormElement>(
    'form[data-cms-part="resource-form"], form[data-cms-part="media-resource-form"]',
  )) {
    const onResourceFormSubmit = () => {
      for (const fallback of resourceForm.querySelectorAll<HTMLInputElement>(
        "input[data-cms-checkbox-fallback]",
      )) {
        fallback.remove();
      }
      for (const cb of resourceForm.querySelectorAll<UiCheckboxElement>("ui-checkbox[name]")) {
        const name = cb.getAttribute("name")?.trim();
        if (!name || cb.disabled) continue;
        const isChecked =
          typeof cb.checked === "boolean"
            ? cb.checked
            : cb.hasAttribute("data-checked") || cb.hasAttribute("default-checked");
        if (!isChecked) {
          const hidden = doc.createElement("input");
          hidden.type = "hidden";
          hidden.name = name;
          hidden.value = "0";
          hidden.setAttribute("data-cms-checkbox-fallback", "true");
          resourceForm.append(hidden);
        }
      }
    };
    resourceForm.addEventListener("submit", onResourceFormSubmit);
    cleanups.push(() =>
      resourceForm.removeEventListener("submit", onResourceFormSubmit),
    );
  }

  const cmsSearchInput = root.querySelector<HTMLInputElement>(
    'input[data-cms-part="search-input"]',
  );
  if (cmsSearchInput) {
    const unregisterSearch = registerShortcut(
      "/",
      () => {
        cmsSearchInput.focus();
        cmsSearchInput.select();
      },
      {
        allowInInput: false,
        description: "Focus CMS search",
      },
    );
    cleanups.push(unregisterSearch);
  }

  const flashRaw = doc.body?.dataset.cmsFlash?.trim();
  if (flashRaw) {
    delete doc.body.dataset.cmsFlash;
    let title = flashRaw;
    let tone = parseTone(doc.body.dataset.cmsFlashTone);
    let description: string | undefined;
    if (flashRaw.startsWith("{")) {
      try {
        const parsed = JSON.parse(flashRaw) as {
          title?: unknown;
          tone?: unknown;
          description?: unknown;
        };
        if (typeof parsed.title === "string" && parsed.title.trim()) {
          title = parsed.title.trim();
        }
        if (typeof parsed.tone === "string") {
          tone = parseTone(parsed.tone);
        }
        if (typeof parsed.description === "string" && parsed.description.trim()) {
          description = parsed.description.trim();
        }
      } catch {
        title = flashRaw;
      }
    }
    notifyCms(title, tone, description);
  }

  let agent: CmsAgent | undefined;
  const shouldInitAgent =
    options.initAgent !== false &&
    (typeof window === "undefined" || !window.__cmsAgent);
  if (shouldInitAgent) {
    const initialized = initCmsAgent(
      options.confirmHandler ? { confirmHandler: options.confirmHandler } : undefined,
    );
    agent = initialized.agent;
    cleanups.push(() => initialized.unregister());
  }

  return {
    agent,
    dispose: () => {
      while (cleanups.length > 0) {
        cleanups.pop()?.();
      }
    },
  };
}

if (typeof document !== "undefined") {
  if (document.readyState === "loading" || document.readyState === "interactive") {
    document.addEventListener(
      "DOMContentLoaded",
      () => {
        initCmsWorkspace(document);
      },
      { once: true },
    );
  } else if (document.body?.hasAttribute("data-cms-page")) {
    initCmsWorkspace(document);
  }
}
