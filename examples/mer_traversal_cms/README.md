# `mer_traversal_cms` — Hybrid URL Dispatch, Traversal, ACL, Custom Renderer & HTML5 DSD Suspense

Demonstrates `@mpkgs/mer` scaling **up** to Pyramid's signature hybrid CMS capabilities while preserving zero magic clamps, consumer-owned `R` regional budgets, and deterministic 0-leak teardown:

- **Hybrid URL Dispatch + Traversal**: `/wiki/*traverse` (with `traverse="/wiki/*traverse"`) resolves hierarchical `CmsResource` nodes (`root` -> `wiki` -> `{guide, architecture, admin}`) implementing `Locatable`, `AclProvider`, and `SyncTraversable`, including Pyramid `@@edit` view selection.
- **Child-to-Root ACL Inheritance & `DENY_ALL` Override**: `root` grants `Allow(Everyone, "view")` and `Allow("role:admin", "edit")`; `/wiki/guide` inherits both; `/wiki/admin` declares `[Allow("role:admin", ALL_PERMISSIONS), DENY_ALL]` overriding root's `Allow(Everyone, "view")`. Evaluated via `ACLHelper.permits`.
- **Pluggable Renderers & RFC 9110 `Accept` Multi-View (`MerMultiView`)**:
  - `text/html` -> `HtmlRenderer` over balanced `effect_html` trees.
  - `text/markdown` -> consumer-defined custom `MarkdownRenderer` (`MerRenderer`) consuming `BeforeRender` globals.
  - `application/json` -> `JsonRenderer` over a real `EffectJsonSchema` (`CmsPageJsonRecord` + `RecordSchemaBuilder` — zero hand-concatenated JSON).
- **Tweens & Custom Exception Views**: `INGRESS -> cms_headers -> EXCVIEW -> MAIN` verified at compile time (`assert_tween_pipeline_matches_config`), with `add_notfound_view(append_slash=True)` (`301` `/wiki` -> `/wiki/` preserving query strings + custom 404 HTML) and `add_forbidden_view` (custom 403 HTML).
- **Zero-JS HTML5 Declarative Shadow DOM Suspense (`GET /stream`)**: ONE statically balanced `HtmlNode` containing `make_dsd_shadow_slot("cms-feed", ...)` (`<template shadowrootmode="open">`) and `h.stream_outlet()` streamed via `stream_suspense_dsd_slot_response` over linear `HttpResponseHandle`.

## Routes

| Request | Status | Representation / Behavior |
|---|---|---|
| `GET /` | `200 OK` | HTML landing page (`effect_html`) |
| `GET /wiki` | `301 Moved Permanently` | `append_slash=True` -> `Location: /wiki/` (preserves query string) |
| `GET /wiki/` | `200 OK` | HTML wiki index |
| `GET /wiki/guide` | `200 OK` | `text/html; charset=utf-8` (`HtmlRenderer`) |
| `GET /wiki/guide` (`Accept: text/markdown`) | `200 OK` | `text/markdown; charset=utf-8` (custom `MarkdownRenderer`) |
| `GET /wiki/guide` (`Accept: application/json`) | `200 OK` | `application/json; charset=utf-8` (`JsonRenderer` + `EffectJsonSchema`) |
| `GET /wiki/guide/@@edit` (no admin header) | `403 Forbidden` | Custom 403 view via `ACLHelper` + `excview_tween_with_dispatcher` |
| `GET /wiki/guide/@@edit` (`X-Demo-Role: admin`) | `200 OK` | HTML edit form |
| `GET /wiki/admin` (no admin header) | `403 Forbidden` | Child `DENY_ALL` overrides root `Allow(Everyone, "view")` |
| `GET /wiki/admin` (`X-Demo-Role: admin`) | `200 OK` | Admin console (`Allow("role:admin", ALL_PERMISSIONS)`) |
| `GET /stream` | `200 OK` | HTML5 DSD Suspense (`<template shadowrootmode="open">` + `<div slot="cms-feed">`) |
| `GET /missing` | `404 Not Found` | Custom 404 HTML view |

## Build, Run & Verify

Ensure workspace `.mojoc` packages (including `dist/mojo/mer.mojoc`) are precompiled first, then from `examples/mer_traversal_cms/`:

```bash
pixi run build
pixi run run
pixi run test
```
