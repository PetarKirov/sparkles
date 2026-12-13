---
status: draft
owner: sparkles:docs
reviewed: 2026-11-18
---

# The Project Catalog — Data Format, Relationships, and Consistency Rules

## Abstract

The Sparkles monorepo tracks its applications, libraries, specifications, and
research catalogs in a single machine-readable registry rather than duplicating
lists across landing pages and Markdown tables. This specification defines that
catalog's JSON schema, its forward-only relationship graph between research,
specifications, and implementations (including proposed specifications that have
no package yet), the consistency rules enforced by `ci`, and how the
documentation site renders views over the data.

## Introduction

Sparkles spans more than fifty `dub` sub-packages alongside dozens of research
catalogs under `docs/research/` and formal specifications under `docs/specs/`.
Readers arrive from different directions: an application user looking for
`hue`, `terminal`, or `editor`; a D developer choosing a library; or an engineer
tracing how a research survey shaped a specification and its implementation.

Maintaining separate curated lists in Vue landing components, `README.md`, and
Markdown tables guarantees drift: a new package or research topic is added to
the repository, its sidebar entry is checked, and the landing pages silently
fall behind. Worse, the relationships between artifacts—which research topics
informed a specification, which package implements a specification, or whether a
specification is a draft proposal without an implementation yet—exist only in
scattered prose.

The project catalog is therefore one JSON file with a schema in
`sparkles:docs`. Every entry declares its kind, category, tags, summary,
canonical links, and **forward-only** relationship edges. Reverse relationships
(such as which specifications were informed by a given research topic) are
computed from those forward edges so no two lists ever need manual
synchronization. A checker in `ci` enforces completeness against `dub.sdl`,
`docs/specs/`, and `docs/research/`, verifies referential integrity, and keeps
specification front matter in sync with the catalog.

This page specifies the catalog data format (§1), the relationship and
lifecycle model (§2), the repository checker rules (§3), and the site
rendering contract (§4). Editorial prose guidelines for specifications and
research remain in [Writing Specification
Docs](../../guidelines/spec-docs.md) and [Writing Research
Docs](../../guidelines/research-docs.md).

## 1. The entry

The catalog lives in `docs/.vitepress/catalog.json`, a JSON array of entry
objects. Each entry describes one first-class artifact in the repository:

| Field          | Type         | Required | Meaning                                                                                                                          |
| -------------- | ------------ | -------- | -------------------------------------------------------------------------------------------------------------------------------- |
| `id`           | string       | yes      | Stable identifier (`apps/hue`, `libs/base`, `specs/ui-vulkan`, `research/async-io`).                                             |
| `kind`         | string       | yes      | One of `flagship-app`, `example-app`, `cli-tool`, `library`, `spec`, `research`.                                                 |
| `title`        | string       | yes      | Display name (`hue`, `sparkles:base`, `UI Vulkan`, `Async I/O`).                                                                 |
| `category`     | string       | yes      | Primary grouping key used by landing-page filters (e.g. `foundation`, `ui`, `systems`).                                          |
| `tags`         | string array | no       | Short capability/topic badges (`@nogc`, `DbI`, `Vulkan`, `io_uring`).                                                            |
| `summary`      | string       | yes      | One to two sentences of plain text describing the artifact.                                                                      |
| `cmd`          | string       | no       | Example invocation command (for applications and CLI tools).                                                                     |
| `links`        | object       | yes      | `{ docs?, spec?, research?, source?, external? }` — site-absolute or external URLs.                                              |
| `status`       | string       | no       | Lifecycle state; required for `spec` (`draft`, `accepted`, `superseded`); optional elsewhere (`active`, `internal`, `upcoming`). |
| `owner`        | string       | no       | For `spec`: owning package (`sparkles:<name>` or `apps/<name>`).                                                                 |
| `informedBy`   | string array | no       | For `spec`: IDs of `research` entries that shaped this specification.                                                            |
| `specs`        | string array | no       | For apps/libs: IDs of `spec` entries governing this package.                                                                     |
| `dependsOn`    | string array | no       | Optional explicit relationship edges to other `library` IDs.                                                                     |
| `supersededBy` | string       | no       | For `spec` with `status: "superseded"`: ID of the replacing `spec` entry.                                                        |
| `internal`     | boolean      | no       | When `true`, excluded from public landing-page grids while remaining valid in the registry.                                      |

**CAT1: Single source.** Every consumer of the project catalog—the VitePress
landing pages, cross-reference strips, and `ci`—**must** read from
`docs/.vitepress/catalog.json` and from no duplicate list.

**CAT2: Unique stable IDs.** Every entry's `id` **must** be unique and use the
canonical prefix matching its `kind`: `apps/<name>` for applications/tools,
`libs/<name>` for libraries, `specs/<name>` for specifications, and
`research/<name>` for research catalogs.

**CAT3: Valid links.** Every link in `links` **must** be either a site-absolute
route starting with `/` (resolving to a published page in `docs/` or `docs/public/`)
or an external `https://` URL.

**CAT4: Non-empty text.** Every entry **must** provide non-empty `title`,
`category`, and `summary`.

## 2. Relationships and Lifecycle

Relationships between research, specifications, and implementations are
directed and stored **forward-only** to avoid bidirectional drift:

1. **Research → Spec (`N:M`)**: Declared on the **spec** via `informedBy`.
   Multiple research topics may feed into one specification, and one research
   topic may inform multiple specifications.
2. **Spec → Implementation (`1:1` or `1:0` when proposed)**: Declared on the
   **spec** via `owner` and `status`:
   - `status: "draft"` — The specification is proposed and **need not** have an
     existing implementation package yet; `owner` may name a planned package or
     be omitted.
   - `status: "accepted"` — The specification is active and its `owner` **must**
     resolve to an existing `apps/*` or `libs/*` entry.
   - `status: "superseded"` — The specification is replaced and `supersededBy`
     **must** resolve to another `spec` entry.
3. **Implementation → Specs (`1:N`)**: Declared on `library` / app entries via
   `specs` when a package is governed by one or more specification suites.

**CAT5: Forward-only edges.** Reverse relationships (e.g., all specifications
informed by a research topic) **must** be derived from forward edges rather than
stored separately in `catalog.json`.

**CAT6: Research references.** Every ID in `informedBy` **must** resolve to an
entry with `kind: "research"`.

**CAT7: Spec references.** Every ID in `specs` and `supersededBy` **must**
resolve to an entry with `kind: "spec"`.

**CAT8: Accepted spec ownership.** A `spec` entry with `status: "accepted"`
**must** declare an `owner` whose target package exists in `dub.sdl` (or as an
`apps/*` / `libs/*` catalog entry). A `spec` with `status: "draft"` **may**
omit `owner` or name a planned package not yet in `dub.sdl`.

## 3. Consistency Rules (`ci check catalog`)

**CAT9: Package completeness.** Every `subPackage` declared in the root
`dub.sdl` **must** have a corresponding `apps/<name>` or `libs/<name>` entry in
`catalog.json`. Internal helper packages (such as `sparkles:test-harness` or
`sparkles:profiling-counters`) fulfill this rule with `"internal": true`.

**CAT10: Docs completeness.** Every top-level specification directory under
`docs/specs/` and every top-level research directory under `docs/research/`
(excluding `srcExclude` paths in `docs/.vitepress/docs-config.json`) **must**
have a corresponding `specs/<name>` or `research/<name>` entry in `catalog.json`.

**CAT11: Referential integrity.** Every ID referenced in `informedBy`, `specs`,
`dependsOn`, and `supersededBy` **must** exist in `catalog.json`, and every
site-absolute path in `links` **must** resolve to a published docs page.

**CAT12: Front-matter synchronization.** When a specification's primary page
(`docs/specs/<name>/SPEC.md` or `index.md`) carries YAML front matter
(`status`, `owner`, `supersededBy`), its values **must** match the
corresponding `specs/<name>` entry in `catalog.json`.

## 4. Site Rendering

**CAT13: Data-driven landing views.** The VitePress landing components
(`HomePage`, `AppsLanding`, `LibsLanding`, `SpecsLanding`, `ResearchLanding`)
**must** render their cards, category filters, and status badges from
`docs/.vitepress/catalog.json`, omitting entries with `"internal": true`.

**CAT14: Proposed spec presentation.** A `spec` entry with `status: "draft"`
and no landed implementation **must** be visibly marked as `Proposed` (or
`Draft`) on `/specs/` so readers distinguish proposed contracts from shipped
implementations.

## 5. Traceability

| Requirement     | Target module / check                                 | Status    |
| --------------- | ----------------------------------------------------- | --------- |
| `CAT1`–`CAT4`   | `sparkles.docs.catalog` (`libs/docs`)                 | Delivered |
| `CAT5`–`CAT8`   | `sparkles.docs.catalog` (`libs/docs`)                 | Delivered |
| `CAT9`–`CAT12`  | `ci check catalog` (`apps/ci`)                        | Delivered |
| `CAT13`–`CAT14` | VitePress theme components (`docs/.vitepress/theme/`) | Planned   |
