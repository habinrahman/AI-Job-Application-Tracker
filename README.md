# Job Tracker — AI-adjacent job application intelligence from Gmail

[![Elixir](https://img.shields.io/badge/Elixir-1.15%2B-purple.svg)](https://elixir-lang.org/)
[![Phoenix](https://img.shields.io/badge/Phoenix-1.8-orange.svg)](https://www.phoenixframework.org/)
[![LiveView](https://img.shields.io/badge/LiveView-1.1-cyan.svg)](https://hexdocs.pm/phoenix_live_view)
[![PostgreSQL](https://img.shields.io/badge/PostgreSQL-Ecto-blue.svg)](https://hexdocs.pm/ecto)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)

**Job Tracker** is a [Phoenix](https://www.phoenixframework.org/) + [LiveView](https://hexdocs.pm/phoenix_live_view) application that signs you in with Google, reads **Gmail (read-only)**, parses subjects and snippets with heuristics, and turns that stream into a **searchable dashboard** of applications, interviews, rejections, and offers—backed by **PostgreSQL** and **Oban** for background sync.

---

## Table of contents

- [Overview](#overview)
- [Features](#features)
- [Screenshots](#screenshots)
- [Why this project is technically interesting](#why-this-project-is-technically-interesting)
- [Architecture](#architecture)
- [Data flow](#data-flow)
- [Setup](#setup)
- [Environment variables](#environment-variables)
- [Usage](#usage)
- [Example use cases](#example-use-cases)
- [Project structure](#project-structure)
- [Database schema](#database-schema)
- [Operations & health](#operations--health)
- [Current limitations](#current-limitations)
- [Roadmap](#roadmap)
- [Contributing](#contributing)
- [License](#license)
- [Credits](#credits)

---

## Overview

Job search generates a **high-volume, semi-structured email trail**: confirmations, rejections, scheduling threads, and noise. This project **ingests** that trail (inbox + sent), **classifies** messages into application-like rows with confidence scores, and exposes a **LiveView UI** so you can filter, correct status, add manual applications, attach **notes**, export **CSV**, and see **pipeline analytics** (rates, funnel-style counts) without handing your mailbox to a third-party SaaS.

**What you get:** a self-hostable, code-first pipeline you can extend (parser rules, caps, RAW capture mode, Oban workers) and show on a portfolio or internal tool.

---

## Features

### Gmail sync

| Capability | Notes |
|------------|--------|
| Google OAuth | [Überauth](https://github.com/ueberauth/ueberauth) + Google strategy; offline refresh tokens for background jobs. |
| Inbox + Sent | `JobTracker.Gmail` lists and fetches from both labels (see caps in code for large-mailbox safety). |
| Background sync | **Oban** cron (`*/30 * * * *`) runs `SyncWorker` for users with a stored refresh token. |
| Manual sync | Dashboard **“Sync now”** runs `Applications.sync_applications/1` in a background task. |
| Last sync time | `users.gmail_last_synced_at` updated after a successful sync. |
| RAW capture mode | Documented in `JobTracker.Applications`—maximizes inserts for inspection; legacy path available for comparison. |
| Incremental strategy | Fetch + parse pipeline is designed for periodic runs; tuning for true Gmail history IDs / partial sync is roadmap material. |

### Application intelligence

| Capability | Notes |
|------------|--------|
| Email parsing | `JobTracker.EmailParser` — company, role, dates, status hints from subject/snippet/from. |
| Confidence | `confidence_score`, `interview_confidence_score`, `application_type` (`real_application`, `maybe_application`, `job_alert`, `newsletter`, `noise`, etc.). |
| Status inference | Applied / interview / offer / rejected heuristics (see parser tests and moduledoc). |
| Parser debug | Set `JOB_TRACKER_PARSER_DEBUG=1` (or `true`) for extra log lines after parse. |
| Interview allowlist | `INTERVIEW_GMAIL_ALLOWLIST` — comma-separated addresses treated as interview signal. |

### Dashboard & product UX

| Capability | Notes |
|------------|--------|
| Grouped & flat views | Toggle and filters for status and application type. |
| Insights | Totals, interview / offer / rejection / “heard back” rates. |
| Data coverage | Gmail vs manual source breakdown. |
| Gmail pipeline card | Last sync display, sync button, **Export CSV** link. |
| Per-application page | Timeline events, manual status corrections, **private notes**. |
| CSV export | `GET /export/applications.csv` (session-authenticated). |

### Analytics & corrections

- Summary cards driven from aggregated counts in `DashboardLive`.
- Manual events and status updates write to `application_events` where applicable.
- Notes per application for follow-ups and recruiter context.

### Automation

- Oban scheduled Gmail sync.
- Mix aliases: `mix dev` / `mix serve` run migrations before the server (fewer “pending migration” surprises).

---

## Screenshots

Placeholders—add your own under `docs/screenshots/` and link them here.

```text
docs/screenshots/dashboard.png   — main dashboard + filters
docs/screenshots/application.png — detail + notes + timeline
```

**Tip:** Capture at 1280×800 with the DaisyUI theme you ship; keep file size reasonable for GitHub.

---

## Why this project is technically interesting

1. **Gmail at scale (practical slice)** — Listing + batching + caps balances API quotas and RAM while still being useful for real mailboxes; refresh-token persistence bridges OAuth and Oban.
2. **Classification without a hosted LLM** — Fast, deterministic heuristics with explicit confidence and types; easy to test and diff from “black box” APIs.
3. **Grouping & dedupe** — Thread ids, synthetic keys in RAW mode, and legacy upsert paths illustrate real ETL tradeoffs.
4. **Data pipeline clarity** — Gmail → parse → classify → persist → LiveView is a small, readable version of event-driven ingestion.
5. **LiveView as the product surface** — Filters, flash, async sync feedback, and CSV export coexist in one Elixir app without a separate SPA.
6. **Operability** — Health JSON endpoint, schema/env Mix tasks, and migration-aware dev aliases mirror how small teams ship.

---

## Architecture

```mermaid
flowchart TB
  subgraph client [Browser]
    UI[LiveView UI]
  end
  subgraph web [JobTrackerWeb]
    R[Router]
    LV[Dashboard / Apps Live]
    AC[AuthController]
    HC[HealthController]
    EC[ExportController]
  end
  subgraph domain [JobTracker]
    ACC[Accounts]
    APP[Applications]
    GM[Gmail]
    EP[EmailParser]
    OB[Oban Workers]
  end
  subgraph data [PostgreSQL]
    PG[(users applications application_events oban_jobs)]
  end
  UI --> R
  R --> LV
  R --> AC
  R --> HC
  R --> EC
  LV --> APP
  AC --> ACC
  APP --> GM
  GM --> EP
  APP --> PG
  ACC --> PG
  OB --> APP
```

| Layer | Technology |
|-------|------------|
| Web | Phoenix 1.8, LiveView, Bandit |
| Language | Elixir ~> 1.15 |
| Data | Ecto 3, PostgreSQL (e.g. Supabase-compatible URL) |
| Auth | Überauth + `ueberauth_google` |
| Jobs | Oban 2.x |
| Assets | Tailwind 4, esbuild |
| Config | Dotenvy in `:dev` / `:test` via `config/runtime.exs` |

---

## Data flow

```mermaid
flowchart LR
  G[Gmail API] --> L[List + fetch messages]
  L --> P[EmailParser]
  P --> C[Classify type + status hints]
  C --> U[Upsert / RAW insert Applications]
  U --> D[LiveView Dashboard]
```

---

## Setup

### Prerequisites

- **Elixir** + **Erlang/OTP** (see `mix.exs`).
- **PostgreSQL** (local, Docker, or hosted URI on port **5432** for migrations).
- **Node** (for Tailwind/esbuild installers when running asset tasks).
- **Google Cloud** project with Gmail API + OAuth client (for sign-in and sync).

### Steps

1. **Clone**

   ```bash
   git clone <your-fork-url> job_tracker
   cd job_tracker
   ```

2. **Dependencies**

   ```bash
   mix deps.get
   ```

3. **Environment**

   ```bash
   mix job_tracker.setup_env
   ```

   Edit **`.env`**: set at least **`DATABASE_URL`**, then OAuth vars when ready.

4. **Database**

   ```bash
   mix ecto.migrate
   ```

5. **Run**

   ```bash
   mix phx.server
   ```

   **Recommended after pulls:** `mix dev` or `mix serve` (migrate + server).

6. Open `http://localhost:4000` (or your `PORT`), sign in with Google, open **Dashboard**.

### Windows notes

- Prefer **`127.0.0.1`** in Google redirect URIs to match defaults in `config/runtime.exs`.
- If Hex/TLS fails on missing CA bundle, set `SSL_CERT_FILE` / `HEX_CACERTS_PATH` to a PEM file (see [curl CA extracts](https://curl.se/docs/caextract.html)). This repo may ship editor hints under `.vscode/` and `scripts/invoke-mix.ps1` for convenience.
- **`MIX_ENV` in `.env` does not switch Mix’s environment** — set `MIX_ENV` in the shell or IDE.

### One-liners (aliases)

| Command | Purpose |
|---------|---------|
| `mix setup` | deps, `ecto.setup`, assets |
| `mix setup.full` | deps, compile, migrate, `phx.server` |
| `mix dev` / `mix serve` | migrate + server |
| `mix diagnostics` | `check_env` + `check_schema` |

---

## Environment variables

Values are **never** printed by `mix job_tracker.check_env`. In **production**, set variables on the host—**`.env` is not loaded from disk in `:prod`** (see `runtime.exs`).

| Variable | Required | Purpose |
|----------|----------|---------|
| `DATABASE_URL` | **Dev & prod** | PostgreSQL connection URI. |
| `SECRET_KEY_BASE` | **Prod**; optional dev | Signing & encryption secret (`mix phx.gen.secret`). |
| `PHX_HOST` | **Prod**; defaults in dev | Canonical host for URLs. |
| `PORT` | No | HTTP port (default `4000`). |
| `GOOGLE_CLIENT_ID` | For OAuth | Google OAuth client ID. |
| `GOOGLE_CLIENT_SECRET` | For OAuth | Google OAuth client secret. |
| `GOOGLE_REDIRECT_URI` | No | Must match Google Console (default uses `127.0.0.1` + `PORT`). |
| `GMAIL_CLIENT_ID` | No | Used if `GOOGLE_CLIENT_ID` is empty. |
| `GMAIL_CLIENT_SECRET` | No | Used if `GOOGLE_CLIENT_SECRET` is empty. |
| `GMAIL_REFRESH_TOKEN` | No | Optional global token; normal flow stores per-user refresh in DB. |
| `SUPABASE_URL` | No | If set, exposes Supabase config to app env (Ecto still uses `DATABASE_URL`). |
| `SUPABASE_ANON_KEY` | No | Supabase client anon key. |
| `SUPABASE_SERVICE_ROLE_KEY` | No | Supabase service role key. |
| `POOL_SIZE` | No | DB pool size override. |
| `ECTO_IPV6` | No | `true` / `1` to prefer IPv6 for DB. |
| `PHX_SERVER` | Releases | Start web endpoint in release pattern. |
| `DNS_CLUSTER_QUERY` | No | DNS cluster query for multi-node. |
| `DATABASE_SSL_VERIFY` | Tests | Relax TLS verify only if you must (not for prod). |
| `MIX_ENV` | Shell | `dev` / `test` / `prod` — set outside `.env` for Mix. |
| `INTERVIEW_GMAIL_ALLOWLIST` | No | Comma-separated from-addresses boosting interview signal. |
| `JOB_TRACKER_PARSER_DEBUG` | No | `1` or `true` → parser debug logs. |

---

## Usage

### Connect Gmail

1. Create OAuth credentials and enable **Gmail API** in Google Cloud.
2. Add authorized redirect URI: `http://127.0.0.1:4000/auth/google/callback` (adjust host/port to match `.env`).
3. Set `GOOGLE_CLIENT_ID` and `GOOGLE_CLIENT_SECRET` in `.env`.
4. Sign in via **Sign in with Google** on the home page.

### Sync emails

- Wait for Oban’s **30-minute** cron, or click **Sync now** on the dashboard (runs in background; refresh after completion).
- **Last full sync** is shown on the Gmail pipeline card once `gmail_last_synced_at` is populated.

### Use the dashboard

- Filter by **status** and **application type**; switch **grouped** vs flat views.
- Read **confidence** from badges/scores on rows (parser-derived, not legal truth).
- Open an application to add **timeline events**, fix status, or save **notes**.

### Correct misclassifications

- Use per-application controls and manual events to reflect reality; parser rules can be tightened in `EmailParser` over time.

### RAW / high-volume mindset

- RAW mode favors capture over suppression—expect noise rows; use filters and types to triage. Tune Gmail caps in `lib/job_tracker/gmail.ex` as you grow.

### Export

- While signed in, open **Export CSV** from the dashboard card or visit `/export/applications.csv`.

### Health check

- `GET /api/health` returns JSON (includes DB ping)—use for load balancers or uptime monitors.

---

## Example use cases

| Persona | How they use it |
|---------|-----------------|
| Active job seeker | Sync Gmail, scan dashboard, add notes on recruiters, export CSV for spreadsheets. |
| Interview-heavy candidate | Filter interview / offer, track rejection rate vs pipeline. |
| Builder / open-source visitor | Fork, run `mix diagnostics`, extend parser or add Kanban/charts (see roadmap). |

---

## Project structure

| Path | Role |
|------|------|
| `lib/job_tracker/` | Domain: `Accounts`, `Applications`, `Gmail`, `EmailParser`, workers |
| `lib/job_tracker_web/` | Router, LiveViews, controllers, layouts, components |
| `priv/repo/migrations/` | Ecto migrations |
| `priv/repo/seeds.exs` | Optional seed data |
| `assets/` | JS/CSS entrypoints |
| `test/` | ExUnit |
| `lib/mix/tasks/` | `job_tracker.*` operational tasks |

---

## Database schema

| Table | Purpose |
|-------|---------|
| `users` | Identity, Google email, Gmail OAuth tokens, **`gmail_last_synced_at`**. |
| `applications` | One row per tracked application thread/message (mode-dependent); company, role, status, confidence, type, Gmail ids, snippets, **`notes`**. |
| `application_events` | Timeline of manual / inferred events. |
| `oban_jobs` | Oban job queue & metadata. |

For exact columns, run `mix ecto.migrations` and read migrations under `priv/repo/migrations/`, or use `mix check.schema` against your database.

---

## Operations & health

| Route | Purpose |
|-------|---------|
| `GET /` | Home / sign-in entry. |
| `GET /dashboard` | Main LiveView dashboard. |
| `GET /applications/new` | Manual application form. |
| `GET /applications/:id` | Detail, notes, timeline. |
| `GET /export/applications.csv` | CSV export (requires session). |
| `GET /api/health` | JSON health + DB connectivity. |
| `GET /auth/google` | OAuth request. |
| `GET /auth/google/callback` | OAuth callback. |
| `DELETE /auth/logout` | End session. |

| Task | Purpose |
|------|--------|
| `mix check.env` | Env presence audit (no secrets printed). |
| `mix check.schema` | Migrations + `information_schema` column audit. |
| `mix diagnostics` | Runs **both** checks above. |
| `mix job_tracker.verify_db` | DB connectivity smoke test. |

---

## Current limitations

- **Heuristic parser** — Will miss edge cases and produce false positives; confidence scores are guides.
- **RAW mode** — Can insert noisy rows by design; dedupe/merge UX is not fully productized.
- **Gmail caps** — Protects dev machines; not yet a full incremental history sync for huge mailboxes.
- **No Chrome extension / ATS scraping** — Gmail-only ingestion in this repo.
- **Charts / Kanban** — Analytics cards exist; rich charting and Kanban board views are partial or roadmap (see existing LiveViews for what’s shipped today).

---

## Roadmap

| Idea | Benefit |
|------|---------|
| Chrome extension | Capture applications outside Gmail threads. |
| Portal / ATS scraping | Deeper status when email is silent. |
| LLM-assist layer | Optional summarization with strict cost controls. |
| Follow-up automation | Scheduled reminders tied to notes/events. |
| Recruiter CRM | Lightweight CRM on top of events + notes. |
| Full Kanban + charts | Visual funnel and stage drag-and-drop. |
| Docker Compose | One-command Postgres + app for contributors. |

---

## Contributing

1. Open an issue or PR with a clear description.
2. Run `mix precommit` before submitting (compile with warnings as errors, format, tests).
3. Read **`AGENTS.md`** for project conventions (Phoenix 1.8, LiveView, Ecto, Tailwind v4).

---

## License

This project is licensed under the [MIT License](LICENSE).

---

## Credits

Built with **[Phoenix](https://www.phoenixframework.org/)**, **[LiveView](https://hexdocs.pm/phoenix_live_view)**, **[Oban](https://hexdocs.pm/oban)**, and the **Elixir** ecosystem. Gmail access uses Google’s APIs under your own OAuth project.
