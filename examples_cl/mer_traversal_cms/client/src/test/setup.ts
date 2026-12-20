import { afterEach } from "vitest";

declare global {
  var __UI_SDK_STRICT__: boolean | undefined;
}

globalThis.__UI_SDK_STRICT__ = true;

HTMLElement.prototype.showPopover = function () {};
HTMLElement.prototype.hidePopover = function () {};
HTMLElement.prototype.togglePopover = function () {
  return false;
};
Element.prototype.getAnimations = () => [];
Element.prototype.scrollIntoView = function () {};
Element.prototype.checkVisibility = () => true;
Element.prototype.getClientRects = () => [] as unknown as DOMRectList;
document.elementFromPoint = () => null;
document.elementsFromPoint = () => [];

globalThis.ResizeObserver = class {
  observe() {}
  unobserve() {}
  disconnect() {}
};

if (typeof window !== "undefined" && typeof window.matchMedia !== "function") {
  window.matchMedia = (query: string) =>
    ({
      matches: false,
      media: query,
      onchange: null,
      addListener() {},
      removeListener() {},
      addEventListener() {},
      removeEventListener() {},
      dispatchEvent() {
        return false;
      },
    }) as MediaQueryList;
}

// jsdom omits form-associated ElementInternals methods required by @ui-sdk/web controls.
const origAttachInternals = HTMLElement.prototype.attachInternals;
HTMLElement.prototype.attachInternals = function () {
  const internals =
    typeof origAttachInternals === "function"
      ? origAttachInternals.call(this)
      : ({} as ElementInternals);
  const patched = internals as unknown as Record<string, unknown>;
  if (typeof patched.setFormValue !== "function") {
    patched.setFormValue = () => {};
  }
  if (typeof patched.setValidity !== "function") {
    patched.setValidity = () => {};
  }
  if (typeof patched.checkValidity !== "function") {
    patched.checkValidity = () => true;
  }
  if (typeof patched.reportValidity !== "function") {
    patched.reportValidity = () => true;
  }
  if (!patched.states) {
    patched.states = new Set<string>();
  }
  return internals;
};

document.head.append(
  Object.assign(document.createElement("style"), {
    textContent: "[popover] { display: block !important }",
  }),
);

afterEach(() => {
  document.body.innerHTML = "";
  document.body.removeAttribute("data-cms-csrf");
  document.body.removeAttribute("data-cms-flash");
  document.body.removeAttribute("data-cms-flash-tone");
  document.body.removeAttribute("data-cms-page");
  sessionStorage.clear();
  if ("modelContext" in document) {
    delete (document as unknown as Record<string, unknown>).modelContext;
  }
});
