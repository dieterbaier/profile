# Agent Instructions

## Repository Workflow

- Inspect the repository before changing code, build logic, documentation, or AI assets.
- Read and apply `general-semantic-contracts.md` before changing architecture content, profile metadata, task contracts, skills, adapters, validators, or generators.
- Preserve user changes. Do not revert unrelated work.
- Prefer existing project patterns in Gradle, AsciiDoc, architecture documentation, generic skill layout, and adapter layout.
- When changing build behavior, run the narrowest relevant Gradle task and report any warnings that remain.
- When working from a GitHub issue or pull request, use the `architecture-knowledge-toolkit` SDLC skills where applicable, including `skills/slice-issues/SKILL.md`, `skills/implement-issue-workflow/SKILL.md`, `skills/architecture-impact/SKILL.md`, `skills/commit-message/SKILL.md`, `skills/pr-review/SKILL.md`, and `skills/post-merge-sync/SKILL.md`. In particular, format issue commit messages according to `skills/commit-message/SKILL.md` from the toolkit, for example `issue_23: Split deploy workflow by target`.

## Contract And Adapter Discovery

- Generic AI instructions live in `general-semantic-contracts.md`, `skills/`, `ai-contracts/`, and `templates/`.
- Agent-specific integration lives under `adapters/<agent>/`.
- Codex-specific instructions live under `adapters/codex/`.
- Do not put generic task workflows under `.codex/`; use `skills/` and keep Codex-only routing in `adapters/codex/`.
- The thin routing wrappers `adapters/codex/AGENTS.md`, `adapters/vibe/AGENTS.md`, `adapters/github-copilot/copilot-instructions.md`, and `adapters/cursor/rules/profile-dieterbaier.mdc` are generated from `skills/**/SKILL.md` by `scripts/build-agent-adapters.js`. Do not edit them by hand; change the canonical skills or the generator, then run `node scripts/build-agent-adapters.js` (or `./gradlew buildAgentAdapters`). CI runs `node scripts/check-agent-adapters.js` (`./gradlew checkAgentAdapters`) to fail on stale adapters.
- Put OpenAI-specific skill UI metadata, such as `openai.yaml`, under `adapters/openai/<skill-name>/`; do not place it under `adapters/codex/skills/<skill-name>/agents/` or `skills/<skill-name>/agents/`.
- Keep GitHub Copilot repository instructions in `.github/copilot-instructions.md` as an entry point only that points back to `adapters/github-copilot/copilot-instructions.md`.

## Architecture Documentation

- This repository belongs to the docs-as-code-toolkit context.
- If architecture documentation, ADRs, quality scenarios, risks, traceability, metadata, templates, validators, or generators are requested, use the architecture-knowledge-toolkit where applicable.
- For toolkit-backed architecture work, use the matching toolkit skills where applicable, including `adr`, `quality-scenario`, `risk`, `traceability-review`, `architecture-impact`, and `domain-modeling`.
- Project-local instructions and contracts win over generic toolkit conventions.
- Architecture source follows the architecture-knowledge-toolkit structure under `src-content/docs`.
- Run `./gradlew validateArchitectureMetamodel` or `./gradlew generateArchitectureArtifacts` after changing architecture metadata or traceability.

Locate the toolkit in this order:

1. `$ARCHITECTURE_KNOWLEDGE_TOOLKIT` if it is set.
2. Otherwise the nearest local `architecture-knowledge-toolkit` checkout found by searching upward from this project directory: `../architecture-knowledge-toolkit`, then the same directory name in each parent directory up to the filesystem root. Do not assume the toolkit is a direct sibling; this project may live outside the toolkit's parent folder.
3. Otherwise a project-local recorded toolkit reference such as a submodule, vendored copy, or pinned path.
4. Otherwise the public repository, preferably at a stable release tag or commit SHA: https://github.com/docs-as-code-toolkit/architecture-knowledge-toolkit

## Profile Artifact Documentation

- Profile content under `src-content/profile` is treated like product source.
- Profile metadata follows `metamodel/profile-artifact.schema.yaml`.
- Use `ai-contracts/profile-artifact-metadata.md` for repeatable AI-assisted profile metadata work.
- Use `skills/profile-artifact-maintenance/SKILL.md` when changing profile pages, CV content, articles, shorts, project entries, or profile metadata.

## Working Sessions

- Start a session with `skills/clock-in/SKILL.md`: establish the repository state from the tools, then pick up a topic from `progress/`.
- End a session with `skills/clock-out/SKILL.md`: refresh the progress files for the topics touched and write the day's diary entry.
- Write diary entries with `skills/diary/SKILL.md`. The diary records why a wrong belief was plausible; it is not architecture documentation.
- Commit diary entries on the `session-diary` branch, never on an issue branch. Clock-out integrates that branch into `main`.
- `progress/<topic>.adoc` says where a topic is and is rewritten wholesale. `diary/YYYY-MM-DD-<slug>.adoc` says what was learned and is append-only once the day is closed.
- Choose the register before writing with `skills/language-profile/SKILL.md`. It decides how an artifact reads; the toolkit decides what it contains.
- These four skills are local for now. They are expected to move into the architecture-knowledge-toolkit; until then do not reference a toolkit equivalent.
- Run `./gradlew validateProfileMetamodel` or `./gradlew generateProfileArtifacts` after changing profile metadata.

## Privacy

- The private home address, private phone number and personal e-mail address are never written to this repository, to a public target, to a test, or to a commit. What is released is listed in ADR-013 (`src-content/docs/arc42/09-architecture-decisions/adr-013-privacy-gate-for-known-contact-values.adoc`).
- Tests use synthetic contact values only. A check's output names file, scope and category, never a value.
- Commits use released e-mail addresses only: the human author's released address, and for an AI assistant only a `Co-authored-by` trailer with its vendor's noreply address. Do not set `user.email` for a commit.
- Install the pre-push privacy check once per clone with `./gradlew installGitHooks` (`scripts/git-hooks/README.adoc`). A clone without it, such as a cloud or mobile session, is not checked before the push; say so when pushing from one.

## AI Contracts

- AI-assisted repeatable work must have an explicit contract under `ai-contracts/`.
- A contract defines the task boundary, accepted inputs, required outputs, invariants, validation checks, and failure behavior.
- Skills and automation that implement such work must reference the relevant contract.
- Do not silently invent missing publication URLs, audience constraints, or article facts. Ask for missing high-impact inputs or mark them as placeholders.

## Article Promotion

- Articles move from `dieterbaier/profile-private` into this repository only through the promotion defined in `ai-contracts/article-promotion.md`. Read it before writing, reviewing, or promoting an article.
- In a private article source, before promotion, every AsciiDoc comment block (`////`) is private-only and never reaches this repository; line comments (`//`) are public.
- Run `./gradlew checkArticlePromotion -PpromoteArticles=<ids>` before any promotion. Never copy private article content here by hand.
- After promotion this repository is the only source of the article. Final edits during `status: preview` happen here, not in `profile-private`; a comment block written here is public.

## Article Summaries

- Use the project-local `$article-summary-pack` skill for summaries, teasers, excerpts, or paste-ready publication drafts derived from articles in `src-content/profile/site/articles`.
- Follow `ai-contracts/article-summary-pack.md`.
- Also preserve article metadata governed by `ai-contracts/profile-artifact-metadata.md`.
- Use `skills/article-summary-pack/SKILL.md` and the HTML templates in `templates/article-summary-pack/` for LinkedIn and Substack outputs.
- When summaries are requested, always write the generated HTML files to `build/summaries/`.
- Do not link summary files from public content or include them in generated site/article targets.
- Default language is German unless the source article or user explicitly asks otherwise.
