import { afterEach, describe, expect, test, vi } from "vitest";
import { screen, within } from "@testing-library/dom";
import userEvent from "@testing-library/user-event";
import { createAgent, registerTools } from "@ui-sdk/web/agent";
import type {
  UiAlertDialogElement,
  UiDialogElement,
  UiSwitchElement,
} from "@ui-sdk/web";
import { initCmsWorkspace, type CmsWorkspaceHandle } from "../../assets/js/cms";
import { renderMarkdownInto } from "../../assets/js/markdown_preview";

let allowConfirm = false;
const sharedAgent = createAgent({
  allow: (step) => (!step.confirm ? true : allowConfirm),
});

let activeHandle: CmsWorkspaceHandle | undefined;

afterEach(() => {
  activeHandle?.dispose();
  activeHandle = undefined;
});

async function tick(): Promise<void> {
  await new Promise((resolve) => setTimeout(resolve, 0));
}

function mountCmsWorkspace(): void {
  document.body.setAttribute("data-cms-csrf", "csrf-test-token-42");
  document.body.innerHTML = `
    <header class="cms-header">
      <div class="cms-header-inner">
        <a class="cms-brand" href="/">Mer Wiki CMS</a>
        <form class="cms-search-form" method="get" action="/search">
          <ui-input id="cms-search-input">
            <input type="search" name="q" aria-label="Wiki search query" placeholder="Search wiki" />
          </ui-input>
          <ui-button>
            <button type="submit">Find pages</button>
          </ui-button>
        </form>
      </div>
    </header>
    <div class="cms-workspace">
      <aside class="cms-sidebar">
        <ui-tree
          id="cms-nav-tree"
          aria-label="Wiki navigation"
          mode="none"
          default-expanded="docs"
          current="docs/getting-started"
          expand-on-press="false"
        >
          <ui-tree-item value="docs" data-href="/wiki/docs">
            <ui-tree-item-label>
              <ui-tree-item-indicator></ui-tree-item-indicator>
              <span>Documentation</span>
            </ui-tree-item-label>
            <ui-tree-group>
              <ui-tree-item value="docs/getting-started" data-href="/wiki/docs/getting-started">
                <ui-tree-item-label><span>Getting Started</span></ui-tree-item-label>
              </ui-tree-item>
              <ui-tree-item value="docs/architecture" data-href="/wiki/docs/architecture">
                <ui-tree-item-label><span>Architecture</span></ui-tree-item-label>
              </ui-tree-item>
            </ui-tree-group>
          </ui-tree-item>
        </ui-tree>
      </aside>
      <main class="cms-main">
        <div class="cms-toolbar-row">
          <ui-toolbar aria-label="Page actions">
            <ui-toolbar-link><a href="/wiki/docs/getting-started">View</a></ui-toolbar-link>
            <ui-toolbar-separator></ui-toolbar-separator>
            <ui-toolbar-link><a href="/wiki/docs/getting-started/@@history">History</a></ui-toolbar-link>
          </ui-toolbar>

          <ui-dialog id="cms-new-node-dialog">
            <ui-dialog-trigger>
              <button type="button" data-variant="solid">Add child</button>
            </ui-dialog-trigger>
            <ui-dialog-backdrop hidden></ui-dialog-backdrop>
            <ui-dialog-content hidden>
              <ui-dialog-title>Create wiki item</ui-dialog-title>
              <ui-dialog-description>Add a nested page or folder under this node.</ui-dialog-description>
              <form id="cms-new-node-form" class="cms-dialog-form" method="post" action="/wiki/docs/@@new">
                <input type="hidden" name="kind" value="page" />
                <input type="hidden" name="acl_preset" value="public" />
                <ui-field id="cms-new-title-field" name="title">
                  <ui-field-label>Item title</ui-field-label>
                  <ui-input id="cms-new-title-input">
                    <input name="title" required />
                  </ui-input>
                  <ui-field-error>Title is required.</ui-field-error>
                </ui-field>
                <ui-field id="cms-new-slug-field" name="slug">
                  <ui-field-label>URL slug</ui-field-label>
                  <ui-input id="cms-new-slug-input">
                    <input name="slug" required />
                  </ui-input>
                  <ui-field-error>Slug is required.</ui-field-error>
                </ui-field>
                <ui-field>
                  <ui-field-label>Node kind</ui-field-label>
                  <ui-select id="cms-new-kind-select" default-value="page">
                    <ui-select-trigger>
                      <button type="button"><ui-select-value></ui-select-value></button>
                    </ui-select-trigger>
                    <ui-select-content hidden>
                      <ui-select-item value="page">Page</ui-select-item>
                      <ui-select-item value="folder">Folder</ui-select-item>
                    </ui-select-content>
                  </ui-select>
                </ui-field>
                <ui-field>
                  <ui-field-label>Initial visibility</ui-field-label>
                  <ui-select id="cms-new-acl-select" default-value="public">
                    <ui-select-trigger>
                      <button type="button"><ui-select-value></ui-select-value></button>
                    </ui-select-trigger>
                    <ui-select-content hidden>
                      <ui-select-item value="public">Public (Everyone)</ui-select-item>
                      <ui-select-item value="members">Members only</ui-select-item>
                      <ui-select-item value="admin_only">Admins only</ui-select-item>
                    </ui-select-content>
                  </ui-select>
                </ui-field>
                <div class="cms-dialog-actions">
                  <ui-dialog-close><button type="button">Cancel</button></ui-dialog-close>
                  <ui-button><button type="submit" data-variant="solid">Create item</button></ui-button>
                </div>
              </form>
            </ui-dialog-content>
          </ui-dialog>

          <form id="cms-delete-form" method="post" action="/wiki/docs/getting-started/@@delete"></form>
          <ui-alert-dialog id="cms-delete-dialog">
            <ui-alert-dialog-trigger>
              <button type="button" data-variant="destructive">Delete page</button>
            </ui-alert-dialog-trigger>
            <ui-alert-dialog-backdrop hidden></ui-alert-dialog-backdrop>
            <ui-alert-dialog-content hidden>
              <ui-alert-dialog-title>Delete this page?</ui-alert-dialog-title>
              <ui-alert-dialog-description>
                This permanently removes this item and any nested child pages.
              </ui-alert-dialog-description>
              <div class="cms-dialog-actions">
                <ui-alert-dialog-close><button type="button">Cancel</button></ui-alert-dialog-close>
                <ui-alert-dialog-close
                  value="confirm"
                  data-agent-confirm="Delete this item and any nested child pages"
                >
                  <button type="button" data-variant="destructive">Delete forever</button>
                </ui-alert-dialog-close>
              </div>
            </ui-alert-dialog-content>
          </ui-alert-dialog>
        </div>

        <form id="cms-edit-form" class="cms-editor-form" method="post" action="/wiki/docs/getting-started/@@edit">
          <input type="hidden" name="published" value="1" />
          <input type="hidden" name="acl_preset" value="public" />
          <ui-field name="title">
            <ui-field-label>Page title</ui-field-label>
            <ui-input id="cms-edit-title">
              <input name="title" required value="Getting Started" />
            </ui-input>
          </ui-field>

          <ui-tabs id="cms-editor-tabs" default-value="write">
            <ui-tabs-list aria-label="Editor mode">
              <ui-tabs-tab value="write"><button type="button">Write</button></ui-tabs-tab>
              <ui-tabs-tab value="preview"><button type="button">Preview</button></ui-tabs-tab>
            </ui-tabs-list>
            <ui-tabs-panel value="write">
              <ui-field name="body_md">
                <ui-field-label>Markdown body</ui-field-label>
                <ui-textarea id="cms-edit-body">
                  <textarea name="body_md"># Welcome</textarea>
                </ui-textarea>
              </ui-field>
            </ui-tabs-panel>
            <ui-tabs-panel value="preview" hidden>
              <article id="cms-markdown-preview" class="cms-prose cms-preview-pane"></article>
            </ui-tabs-panel>
          </ui-tabs>

          <ui-field class="cms-switch-field">
            <ui-field-label>Published</ui-field-label>
            <ui-switch id="cms-published-switch" default-checked>
              <ui-switch-thumb></ui-switch-thumb>
            </ui-switch>
          </ui-field>

          <ui-field>
            <ui-field-label>Access level</ui-field-label>
            <ui-select id="cms-acl-select" default-value="public">
              <ui-select-trigger>
                <button type="button"><ui-select-value></ui-select-value></button>
              </ui-select-trigger>
              <ui-select-content hidden>
                <ui-select-item value="public">Public (Everyone)</ui-select-item>
                <ui-select-item value="members">Members only</ui-select-item>
                <ui-select-item value="admin_only">Admins only</ui-select-item>
              </ui-select-content>
            </ui-select>
          </ui-field>

          <ui-field name="note">
            <ui-field-label>Revision note</ui-field-label>
            <ui-input id="cms-edit-note">
              <input name="note" value="" />
            </ui-input>
          </ui-field>

          <ui-button>
            <button type="submit" data-variant="solid">Save revision</button>
          </ui-button>
        </form>
      </main>
    </div>

    <ui-alert-dialog id="agent-confirm-dialog" data-agent-hidden>
      <ui-alert-dialog-backdrop hidden></ui-alert-dialog-backdrop>
      <ui-alert-dialog-content hidden>
        <ui-alert-dialog-title>Confirm agent action</ui-alert-dialog-title>
        <ui-alert-dialog-description id="agent-confirm-description"></ui-alert-dialog-description>
        <ui-alert-dialog-close><button type="button">Cancel</button></ui-alert-dialog-close>
        <ui-alert-dialog-close value="confirm"><button type="button">Approve</button></ui-alert-dialog-close>
      </ui-alert-dialog-content>
    </ui-alert-dialog>

    <ui-toast-region id="cms-toasts" data-agent-hidden>
      <template>
        <ui-toast>
          <ui-toast-title></ui-toast-title>
          <ui-toast-description></ui-toast-description>
        </ui-toast>
      </template>
    </ui-toast-region>
  `;
}

describe("Mer Traversal CMS @ui-sdk/web workspace", () => {
  test("tree keyboard navigation moves focus and Enter activates node data-href", async () => {
    mountCmsWorkspace();
    const navigate = vi.fn();
    const user = userEvent.setup();
    activeHandle = initCmsWorkspace(document, { navigate, initAgent: false });
    await tick();

    const currentItem = screen.getByRole("treeitem", { name: "Getting Started" });
    expect(currentItem.getAttribute("aria-current")).toBe("page");
    currentItem.focus();

    await user.keyboard("{ArrowDown}{Enter}");
    await tick();

    expect(navigate).toHaveBeenCalledWith("/wiki/docs/architecture");
  });

  test("new child dialog returns focus on Cancel, blocks empty submit with validation, and syncs hidden selects", async () => {
    mountCmsWorkspace();
    const user = userEvent.setup();
    activeHandle = initCmsWorkspace(document, { navigate: vi.fn(), initAgent: false });
    await tick();

    const trigger = screen.getByRole("button", { name: "Add child" });
    expect(trigger.getAttribute("aria-disabled")).toBeNull();
    const dialog = document.getElementById("cms-new-node-dialog") as UiDialogElement;
    const form = document.getElementById("cms-new-node-form") as HTMLFormElement;

    let submits = 0;
    form.addEventListener("submit", (event) => {
      event.preventDefault();
      submits += 1;
    });

    await user.click(trigger);
    await tick();
    expect(dialog.open).toBe(true);

    const dialogContent = dialog.querySelector("ui-dialog-content") as HTMLElement;
    await user.click(within(dialogContent).getByRole("button", { name: "Cancel" }));
    await tick();
    expect(dialog.open).toBe(false);
    expect(document.activeElement).toBe(trigger);

    await user.click(trigger);
    await tick();
    expect(dialog.open).toBe(true);

    const submitBtn = within(dialogContent).getByRole("button", { name: "Create item" });
    expect(submitBtn.getAttribute("aria-disabled")).toBeNull();
    await user.click(submitBtn);
    await tick();

    expect(submits).toBe(0);
    const titleError = dialogContent.querySelector("#cms-new-title-field ui-field-error");
    expect(titleError?.hasAttribute("hidden")).toBe(false);
    expect(titleError?.textContent).toContain("Title is required.");

    const titleInput = within(dialogContent).getByLabelText<HTMLInputElement>("Item title");
    await user.type(titleInput, "Release Notes");
    await tick();

    const slugInput = within(dialogContent).getByLabelText<HTMLInputElement>("URL slug");
    expect(slugInput.value).toBe("release-notes");

    const kindSelect = dialogContent.querySelector("#cms-new-kind-select") as HTMLElement;
    const kindTrigger = within(kindSelect).getByRole("combobox");
    await user.click(kindTrigger);
    await tick();
    await user.click(within(kindSelect).getByRole("option", { name: "Folder" }));
    await tick();

    const aclSelect = dialogContent.querySelector("#cms-new-acl-select") as HTMLElement;
    const aclTrigger = within(aclSelect).getByRole("combobox");
    await user.click(aclTrigger);
    await tick();
    await user.click(within(aclSelect).getByRole("option", { name: "Members only" }));
    await tick();

    const hiddenKind = form.querySelector<HTMLInputElement>('input[name="kind"]');
    const hiddenAcl = form.querySelector<HTMLInputElement>('input[name="acl_preset"]');
    const hiddenCsrf = form.querySelector<HTMLInputElement>('input[name="csrf_token"]');
    expect(hiddenKind?.value).toBe("folder");
    expect(hiddenAcl?.value).toBe("members");
    expect(hiddenCsrf?.value).toBe("csrf-test-token-42");

    await user.click(submitBtn);
    await tick();
    expect(submits).toBe(1);
  });

  test("editor tabs preview safe Markdown without javascript links and switch toggles published hidden input via Space", async () => {
    mountCmsWorkspace();
    const user = userEvent.setup();
    activeHandle = initCmsWorkspace(document, { navigate: vi.fn(), initAgent: false });
    await tick();

    const textarea = screen.getByLabelText<HTMLTextAreaElement>("Markdown body");
    await user.clear(textarea);
    textarea.focus();
    await user.paste(
      "# Architecture\n\n- Traversable tree\n- `Effect[A, E, R]`\n\n[Bad](javascript:alert(1)) and [Docs](/wiki/docs)",
    );
    await tick();

    const writeTab = screen.getByRole("tab", { name: "Write" });
    writeTab.focus();
    await user.keyboard("{ArrowRight}");
    await tick();

    const previewTab = screen.getByRole("tab", { name: "Preview" });
    expect(previewTab.getAttribute("aria-selected")).toBe("true");

    const preview = document.getElementById("cms-markdown-preview") as HTMLElement;
    expect(preview.querySelector("h1")?.textContent).toBe("Architecture");
    expect(preview.querySelectorAll("ul li")).toHaveLength(2);
    expect(preview.querySelector("code")?.textContent).toBe("Effect[A, E, R]");
    expect(preview.querySelector('a[href="/wiki/docs"]')?.textContent).toBe("Docs");
    expect(preview.querySelector('a[href^="javascript:"]')).toBeNull();
    expect(preview.textContent).toContain("Bad");

    renderMarkdownInto(preview, "```mojo\ndef main(): pass\n```\n\n> Quoted\n\n[Data](data:text/html,hi)");
    expect(preview.querySelector("pre code")?.textContent).toBe("def main(): pass");
    expect(preview.querySelector("blockquote p")?.textContent).toBe("Quoted");
    expect(preview.querySelector('a[href^="data:"]')).toBeNull();

    const publishedSwitch = document.getElementById(
      "cms-published-switch",
    ) as UiSwitchElement;
    const editForm = document.getElementById("cms-edit-form") as HTMLFormElement;
    const publishedHidden = editForm.querySelector<HTMLInputElement>(
      'input[name="published"]',
    );
    expect(publishedHidden?.value).toBe("1");

    publishedSwitch.focus();
    await user.keyboard(" ");
    await tick();
    expect(publishedSwitch.checked).toBe(false);
    expect(publishedHidden?.value).toBe("0");

    await user.keyboard(" ");
    await tick();
    expect(publishedSwitch.checked).toBe(true);
    expect(publishedHidden?.value).toBe("1");
  });

  test("delete alert dialog does not submit on Cancel with focus return and submits on Confirm", async () => {
    mountCmsWorkspace();
    const user = userEvent.setup();
    activeHandle = initCmsWorkspace(document, { navigate: vi.fn(), initAgent: false });
    await tick();

    const deleteForm = document.getElementById("cms-delete-form") as HTMLFormElement;
    const deleteDialog = document.getElementById(
      "cms-delete-dialog",
    ) as UiAlertDialogElement;
    const trigger = screen.getByRole("button", { name: "Delete page" });
    expect(trigger.getAttribute("aria-disabled")).toBeNull();

    let deleteSubmits = 0;
    deleteForm.addEventListener("submit", (event) => {
      event.preventDefault();
      deleteSubmits += 1;
    });

    await user.click(trigger);
    await tick();
    expect(deleteDialog.open).toBe(true);

    const content = deleteDialog.querySelector("ui-alert-dialog-content") as HTMLElement;
    await user.click(within(content).getByRole("button", { name: "Cancel" }));
    await tick();
    expect(deleteDialog.open).toBe(false);
    expect(deleteSubmits).toBe(0);
    expect(document.activeElement).toBe(trigger);

    await user.click(trigger);
    await tick();
    await user.click(within(content).getByRole("button", { name: "Delete forever" }));
    await tick();

    expect(deleteDialog.open).toBe(false);
    expect(deleteSubmits).toBe(1);
    expect(
      deleteForm.querySelector<HTMLInputElement>('input[name="csrf_token"]')?.value,
    ).toBe("csrf-test-token-42");
  });

  test("agent snapshot labels controls, enforces data-agent-confirm on Delete, and registers WebMCP tools", async () => {
    mountCmsWorkspace();
    activeHandle = initCmsWorkspace(document, { navigate: vi.fn(), initAgent: false });
    await tick();

    const deleteForm = document.getElementById("cms-delete-form") as HTMLFormElement;
    let deleteSubmits = 0;
    deleteForm.addEventListener("submit", (event) => {
      event.preventDefault();
      deleteSubmits += 1;
    });

    const components = sharedAgent
      .snapshot()
      .filter(
        (entry) =>
          !entry.offPage &&
          entry.component !== "more" &&
          entry.component !== "closed",
      );
    for (const entry of components) {
      expect(
        entry.label,
        `${entry.component} ${entry.ref} has no label`,
      ).toBeTruthy();
    }

    const labels = components.map((entry) => entry.label);
    for (const expected of [
      "Wiki navigation",
      "Add child",
      "Delete page",
      "Page title",
      "Markdown body",
      "Published",
      "Access level",
      "Save revision",
    ]) {
      expect(labels, `${expected} missing from snapshot`).toContain(expected);
    }
    expect(JSON.stringify(components)).not.toContain("toast");
    expect(JSON.stringify(components)).not.toContain("Confirm agent action");

    const editRes = await sharedAgent.act({
      steps: [
        { ref: "Page title", action: "setValue", args: ["Updated Guide"] },
        { ref: "Published", action: "setChecked", args: [false] },
        { ref: "Access level", action: "setValue", args: ["Members only"] },
      ],
    });
    expect(editRes.ok, editRes.error?.message).toBe(true);
    await tick();

    const editForm = document.getElementById("cms-edit-form") as HTMLFormElement;
    expect(screen.getByLabelText<HTMLInputElement>("Page title").value).toBe(
      "Updated Guide",
    );
    expect(
      editForm.querySelector<HTMLInputElement>('input[name="published"]')?.value,
    ).toBe("0");
    expect(
      editForm.querySelector<HTMLInputElement>('input[name="acl_preset"]')?.value,
    ).toBe("members");

    allowConfirm = false;
    const denied = await sharedAgent.act({
      steps: [{ ref: "Delete page", action: "press", args: ["Delete forever"] }],
    });
    expect(denied.ok).toBe(false);
    expect(deleteSubmits).toBe(0);

    allowConfirm = true;
    const approved = await sharedAgent.act({
      steps: [{ ref: "Delete page", action: "press", args: ["Delete forever"] }],
    });
    expect(approved.ok, approved.error?.message).toBe(true);
    await tick();
    expect(deleteSubmits).toBe(1);

    const tools = new Map<
      string,
      { execute: (input: object) => Promise<unknown> }
    >();
    Object.assign(document, {
      modelContext: {
        registerTool: async (tool: {
          name: string;
          execute: (input: object) => Promise<unknown>;
        }) => {
          tools.set(tool.name, tool);
        },
        unregisterTool: (name: string) => {
          tools.delete(name);
        },
      },
    });

    const unregister = registerTools(sharedAgent, { allow: () => true });
    await tick();

    expect(tools.has("snapshot")).toBe(true);
    const snapResult = await tools.get("snapshot")!.execute({});
    expect(Array.isArray(snapResult)).toBe(true);
    unregister();
  });

  test("canonical admin CMS list and form pages register all @ui-sdk/web controls, pass strict agent checks, and enforce delete confirmation", async () => {
    document.body.innerHTML = `
      <main id="cms-main-content" class="cms-main">
        <section data-cms-part="page-container" data-page="list">
          <nav aria-label="Breadcrumb" data-cms-part="breadcrumb">
            <ol data-cms-part="breadcrumb-list">
              <li data-cms-part="breadcrumb-item"><a href="/admin/cms">Dashboard</a></li>
              <li data-cms-part="breadcrumb-item" aria-current="page">Wiki Pages</li>
            </ol>
          </nav>
          <header data-cms-part="page-header">
            <div data-cms-part="page-heading">
              <h1 data-cms-part="page-title">Wiki Pages</h1>
            </div>
            <ui-button>
              <a href="/admin/cms/pages/new" data-cms-part="new-action" data-variant="primary">New</a>
            </ui-button>
          </header>
          <ui-toolbar aria-label="Filter" data-cms-part="list-toolbar">
            <form method="GET" action="/admin/cms/pages" role="search" aria-label="Search" data-cms-part="list-search-form">
              <ui-input-group data-cms-part="search-input-group">
                <ui-input>
                  <input type="search" id="contentmgmt-search" name="search" value="" placeholder="Search" aria-label="Search" data-cms-part="search-input" data-shortcut="/" />
                </ui-input>
                <ui-input-clear>
                  <button type="button" aria-label="Clear"></button>
                </ui-input-clear>
              </ui-input-group>
              <ui-button>
                <button type="submit" data-cms-part="search-submit" data-variant="outline">Filter</button>
              </ui-button>
            </form>
            <ui-separator orientation="vertical" data-cms-part="toolbar-divider"></ui-separator>
            <ui-toolbar-group role="group" aria-label="Filter" data-cms-part="filter-group">
              <ui-button><a href="/admin/cms/pages?acl=public" data-cms-part="filter-chip" data-variant="outline" data-state="inactive">Public</a></ui-button>
              <ui-button><a href="/admin/cms/pages?acl=members" data-cms-part="filter-chip" data-variant="outline" data-state="inactive">Members</a></ui-button>
            </ui-toolbar-group>
          </ui-toolbar>
          <section data-cms-part="list-section" data-section="results">
            <div data-cms-part="list-items" data-layout="grid">
              <article data-cms-part="list-item" data-item-key="1">
                <div data-cms-part="list-item-body">
                  <header data-cms-part="list-item-header">
                    <h3 data-cms-part="list-item-title"><a href="/admin/cms/pages/1">Administration</a></h3>
                    <span data-cms-part="badge" data-variant="outline">published</span>
                  </header>
                  <div data-cms-part="list-item-actions">
                    <ui-button>
                      <a href="/admin/cms/pages/1/edit" aria-label="Edit: Administration" data-cms-part="item-action" data-variant="ghost">Edit</a>
                    </ui-button>
                    <form id="row-delete-form" method="POST" action="/admin/cms/pages/1/delete" data-cms-part="delete-form">
                      <input type="hidden" name="csrf_token" value="row-csrf-1" />
                      <ui-alert-dialog aria-label="Delete: Administration" data-cms-part="delete-confirm-dialog" data-variant="destructive">
                        <ui-alert-dialog-trigger>
                          <button type="button" aria-label="Delete: Administration">Delete</button>
                        </ui-alert-dialog-trigger>
                        <ui-alert-dialog-backdrop hidden></ui-alert-dialog-backdrop>
                        <ui-alert-dialog-content hidden>
                          <ui-alert-dialog-title>Delete: Administration</ui-alert-dialog-title>
                          <ui-alert-dialog-description>Delete Administration?</ui-alert-dialog-description>
                          <div data-slot="row" data-cms-part="dialog-actions">
                            <ui-alert-dialog-close>
                              <button type="button">Cancel</button>
                            </ui-alert-dialog-close>
                            <ui-alert-dialog-close value="confirm">
                              <button type="submit" data-agent-confirm="Delete Administration?">Confirm</button>
                            </ui-alert-dialog-close>
                          </div>
                        </ui-alert-dialog-content>
                      </ui-alert-dialog>
                    </form>
                  </div>
                </div>
              </article>
            </div>
          </section>
        </section>

        <form id="cms-resource-form" method="POST" action="/admin/cms/pages" data-cms-part="resource-form">
          <ui-field name="title" required data-cms-part="text-field">
            <ui-field-label>Title</ui-field-label>
            <ui-input><input type="text" id="title" name="title" value="" required /></ui-input>
            <ui-field-error></ui-field-error>
          </ui-field>
          <ui-field name="acl_preset" data-cms-part="select-field">
            <ui-field-label>Access Policy</ui-field-label>
            <ui-select id="acl-preset" name="acl_preset" default-value="public">
              <ui-select-trigger>
                <button type="button" aria-label="Access Policy"><ui-select-value></ui-select-value></button>
              </ui-select-trigger>
              <ui-select-content hidden>
                <ui-select-list>
                  <ui-select-item value="public"><ui-select-item-text>Public</ui-select-item-text><ui-select-item-indicator></ui-select-item-indicator></ui-select-item>
                  <ui-select-item value="members"><ui-select-item-text>Members</ui-select-item-text><ui-select-item-indicator></ui-select-item-indicator></ui-select-item>
                </ui-select-list>
              </ui-select-content>
            </ui-select>
            <ui-field-error></ui-field-error>
          </ui-field>
          <ui-field name="published" data-cms-part="checkbox-field">
            <label>
              <ui-checkbox id="published" name="published" value="1" default-checked>
                <ui-checkbox-indicator></ui-checkbox-indicator>
              </ui-checkbox>
              <span>Published</span>
            </label>
          </ui-field>
          <div data-cms-part="form-actions">
            <ui-button>
              <button type="submit" name="submit_action" value="create" data-cms-part="submit-action" data-variant="primary">Create</button>
            </ui-button>
          </div>
        </form>
      </main>
    `;

    activeHandle = initCmsWorkspace(document, { navigate: vi.fn(), initAgent: false });
    await tick();

    for (const tag of [
      "ui-input-group",
      "ui-input-clear",
      "ui-checkbox",
      "ui-pagination",
      "ui-alert-dialog",
      "ui-select",
    ]) {
      expect(customElements.get(tag), `${tag} must be registered`).toBeDefined();
    }

    const rowDeleteForm = document.getElementById("row-delete-form") as HTMLFormElement;
    let rowDeleteSubmits = 0;
    rowDeleteForm.addEventListener("submit", (event) => {
      event.preventDefault();
      rowDeleteSubmits += 1;
    });

    const components = sharedAgent
      .snapshot()
      .filter((entry) => !entry.offPage && entry.component !== "more" && entry.component !== "closed");
    for (const entry of components) {
      expect(entry.label, `${entry.component} ${entry.ref} has no label`).toBeTruthy();
    }
    const labels = components.map((entry) => entry.label);
    for (const expected of [
      "New",
      "Search",
      "Filter",
      "Edit: Administration",
      "Delete: Administration",
      "Title",
      "Access Policy",
      "Published",
      "Create",
    ]) {
      expect(labels, `${expected} missing from snapshot`).toContain(expected);
    }

    const formEditRes = await sharedAgent.act({
      steps: [
        { ref: "Title", action: "setValue", args: ["Runbook"] },
        { ref: "Access Policy", action: "setValue", args: ["Members"] },
        { ref: "Published", action: "setChecked", args: [false] },
      ],
    });
    expect(formEditRes.ok, formEditRes.error?.message).toBe(true);
    await tick();

    const resourceForm = document.getElementById("cms-resource-form") as HTMLFormElement;
    resourceForm.addEventListener("submit", (event) => event.preventDefault());
    resourceForm.dispatchEvent(new Event("submit", { bubbles: true, cancelable: true }));
    expect(
      resourceForm.querySelector<HTMLInputElement>('input[name="published"][data-cms-checkbox-fallback]')?.value,
    ).toBe("0");

    allowConfirm = false;
    const denied = await sharedAgent.act({
      steps: [{ ref: "Delete: Administration", action: "press", args: ["Confirm"] }],
    });
    expect(denied.ok).toBe(false);
    expect(rowDeleteSubmits).toBe(0);

    allowConfirm = true;
    const approved = await sharedAgent.act({
      steps: [{ ref: "Delete: Administration", action: "press", args: ["Confirm"] }],
    });
    expect(approved.ok, approved.error?.message).toBe(true);
    await tick();
    expect(rowDeleteSubmits).toBe(1);
    expect(
      rowDeleteForm.querySelector<HTMLInputElement>('input[name="csrf_token"]')?.value,
    ).toBe("row-csrf-1");
  });
});
