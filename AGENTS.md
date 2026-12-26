# Repository guidance

## Working in the repository

- Read [architecture and conventions](docs/llm-guides/architecture.md) before changing code, and the relevant [task guides](docs/llm-guides/README.md).
- Rails code lives in `app/`; keep business logic in models, concerns and POROs, with thin controllers. JavaScript is in `app/javascript/`, components in `app/components/`, assets in `app/assets/`, and configuration in `config/`.
- Minitest tests mirror `app/` under `test/`; fixtures are in `test/fixtures/`. Migrations and schema are in `db/`, scripts in `bin/`, shared libraries in `lib/`.
- Use `Current.user` and `Current.family`, never `current_user` or `current_family`. Preserve family tenancy and existing authorization boundaries.
- Prefer built-in Rails patterns and established dependencies. New dependencies need a strong technical or business reason. Keep changes focused, readable and consistent with nearby code.
- Keep comments focused on non-obvious intent, constraints, and current behavior—not implementation diaries or issue/PR history. Put that history in commits and PR descriptions. Update or remove stale comments when changing code.
- Ruby uses two-space indentation, `snake_case` methods/variables and `CamelCase` classes. JavaScript uses `lowerCamelCase` variables/functions and `PascalCase` classes; follow Biome. Keep domain logic out of ERB.
- Never commit secrets; use environment variables and `.env.local` for local configuration.
- Do not start `rails server`, touch `tmp/restart.txt`, run `rails credentials`, or automatically run migrations. Setup and database commands in the [development guide](docs/llm-guides/development.md) are for explicitly requested environment work.
- To run the Sure Desktop app, follow [desktop/CLAUDE.md](desktop/CLAUDE.md): agents use `npm run dev:agent` (its own port and data) and never the human's `npm run dev:local` or port 3000.
- New migrations use the current Rails migration version; leave historical migration versions intact.

## Tests and pull requests

- Use Minitest and fixtures for behavioral tests, with Mocha and VCR where needed. RSpec/rswag is for OpenAPI documentation only. Follow the [testing guide](docs/llm-guides/testing.md).
- Run `bin/rails test` and ensure it is green before pushing. Before opening a PR, run **all** checks in the [pre-PR checklist](docs/llm-guides/development.md#before-opening-a-pull-request): full Rails tests, applicable system tests, Ruby and ERB lint, Biome and Brakeman. Only create the PR when all required checks pass.
- Commits use imperative subjects of at most 72 characters, with rationale and issue references where relevant. Target `main` with small, cohesive changes.
- PRs explain the problem, resulting behavior and validation; link issues and include screenshots for UI changes and migration notes when applicable. Ensure CI passes and the branch is up to date before requesting review; see [CONTRIBUTING.md](CONTRIBUTING.md).

## UI changes

When touching ERB, view components or CSS, follow the [design system guide](docs/llm-guides/design-system.md):

- Use functional tokens from `app/assets/tailwind/sure-design-system.css`, such as `bg-container`, `text-primary`, `border-primary`, `bg-warning/10` and `text-destructive`. No raw Tailwind palette classes or hex literals.
- Check `app/components/DS/` first for alerts, badges, buttons, disclosures, dialogs and inputs. Use existing `DS::*` primitives.
- If the same hand-built shape appears at least twice in a diff with no DS equivalent, propose a new `DS::*` primitive before the second copy lands.
- Use the `icon` helper, never `lucide_icon` directly; no raw SVG outside DS primitives. Use `t()` for user-facing strings and scale tokens instead of arbitrary pixel values when a scale token fits.
- Adding styles to `app/assets/tailwind/sure-design-system.css` or `app/assets/tailwind/application.css` requires explicit permission.
- When changing Transactions or Account Activity, verify both classic and compact layouts on desktop and mobile. To test Compact table, enable preview features under **Settings → Preferences**, then enable **Compact table** under **Settings → Appearance → Transactions**.
- Reviewers escalate DS reuse and repeated-shape violations to close/rewrite; token and icon/SVG/localization/scale violations are request-changes.

## API changes

Adding or modifying `app/controllers/api/v1/` endpoints requires Minitest behavioral coverage and corresponding **documentation-only** rswag specs in `spec/requests/api/v1/`. Reusable schemas belong in `spec/swagger_helper.rb`; regenerate `docs/api/openapi.yaml` with `RAILS_ENV=test bundle exec rake rswag:specs:swaggerize` after changes.

**Post-commit API consistency:** after every API endpoint commit, follow the [API checklist](docs/llm-guides/api-endpoint-consistency.md): Minitest coverage, no behavioral assertions in rswag, and the shared `X-Api-Key` authentication pattern in those tests/specs.

## Provider and feature work

- Read [provider sync guidance](docs/llm-guides/providers.md) when changing imports, pending transactions, FX metadata or diagnostics. Use `DebugLogEntry.capture(...)` for support-relevant failures and partial responses, with provider/source metadata and family/account-provider context where available.
- For securities providers, follow [adding a securities provider](docs/llm-guides/adding-a-securities-provider.md).
- Feature requests built by coordinated agents are tracked in [docs/features](docs/features/README.md); follow its protocol to claim, build and hand off a feature.
- For AI transports, AI HTTP clients, AI usage rows or tracing, follow the [AI pipeline guide](docs/llm-guides/ai-pipeline.md).
- For feature rollout, follow [preview-feature gating](docs/llm-guides/gating-a-preview-feature.md); for goals, read the [Goals guide](docs/llm-guides/goals.md).
- **New families:** every new family is seeded with the localized default categories and starts with the Merchant matcher, Category classifier and AI categorization rules on (merchant detection off). Code or tests that build their own categories on a new family pass `seed_default_categories: false` to `Family.create!`/`new`, or they collide on the (family, name) index.
- **PDF imports:** `ProcessPdfJob` records its stage (queued, reading, extracting, matching) and timings in `imports.processing_progress` through `PdfImport::Progress#advance_progress!`; the processing page polls it for the steps and ETA. It writes with `update_columns` on purpose: the stuck-import reaper reads `updated_at` as when the claim was taken. Show new processing states through that concern, not a spinner.
- **Statement extraction** (`Ai::PdfReading#extract`) keeps each model request short: text is cut into units of `EXTRACT_CHUNK_CHARS` before a transaction row (`ROW_START`), never inside one; `batch_token_limit` caps how many units one request carries; first and last pages are read first (`ExtractStatementOverview`) and every batch gets that context plus what earlier batches found. Keep a long statement's request time bounded by these, not by raising timeouts alone. The local-AI request timeout lives in `desktop/src-tauri/src/local_ai.rs`.
- **A new `Ai::Generations::*`** needs its prompt folder, a test file, a sample in `test/architecture/ai_schemas_test.rb` and an entry in `test/architecture/ai_prompts_test.rb`; the [AI pipeline guide](docs/llm-guides/ai-pipeline.md) lists the steps.
- **Test documents:** never commit a user's real statement or other financial document as a fixture. Keep it local (`.git/info/exclude`) or use a synthetic one.
