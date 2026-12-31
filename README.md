# 📄 Personal Profile of Dieter Baier as running example of a Documentation Pipeline

![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)
![Content: Proprietary](https://img.shields.io/badge/Content-Proprietary-red.svg)

![Docs-as-Code](https://img.shields.io/badge/Docs--as--Code-Toolkit-blue)
> ![docs-as-code-toolkit-logo](https://docs-as-code-toolkit.github.io/docs-as-code/assets/logo/toolkit-logo_160.png)
> 
> Part of the **Docs-as-Code Toolkit**  
> → [https://github.com/docs-as-code-toolkit](https://github.com/docs-as-code-toolkit)

A **single-source documentation pipeline** for generating
**CVs, websites, and architecture documentation** — fully reproducible and CI-ready.

Maintaining a personal profile across multiple platforms is painful and error-prone.

This project solves that by using a **single source of truth**...
It now treats both the architecture documentation and the profile content as
validated Docs-as-Code knowledge artifacts.

As a running example of the Docs-as-Code Toolkit, this project shows both
layers in practice: structured source knowledge and metadata are maintained one
layer above publishing, while `docs-toolbox` provides the reproducible runtime
that renders the derived website, README, CV, article, and architecture
outputs. Tools such as [docToolchain](https://github.com/docToolchain) could be
combined with the same source approach when a project needs a different
publishing workflow.

## 🧠 What this demonstrates

- Documentation as Code in practice
- Reproducible builds across environments
- Separation of content and presentation
- Automated personal branding pipeline
- Architecture knowledge managed above the publishing layer

---

## ✨ Features

* 📚 Generate **HTML, PDF, and Markdown** from AsciiDoc
* 🔁 Multi-step pipeline (Asciidoctor → DocBook → Pandoc)
* 🧩 Modular Gradle build (custom tasks, reusable config)
* 🐳 Fully containerized build environment
* ⚙️ Works locally and in GitHub Actions
* 🎯 Deterministic builds (no “works on my machine”)
* 🧭 architecture-knowledge-toolkit style architecture metadata, ADRs, quality scenarios, risks, validation, and generated traceability
* 🪪 Profile artifact metadata for articles, shorts, CV, README, profile pages, and project entries
* 📇 Contact page at a stable address with a QR code, and a local vCard business card with its own QR code

---

## 🏗️ Architecture Overview

```mermaid
graph TD
  A[AsciiDoc] --> B[Asciidoctor]
  B --> C[HTML / PDF]
  A --> D[DocBook]
  D --> E[Pandoc]
  E --> F[Markdown]
```

Additional steps:

* Asset processing (fonts, images, icons)
* Cleanup / housekeeping
* CI/CD deployment

---

## 🔒 Private-to-public article lifecycle

An article should be able to be written, reviewed, and published without
becoming public merely by existing in a repository. Drafts therefore live in a
second, private repository —
[`dieterbaier/profile-private`](https://github.com/dieterbaier/profile-private),
which is not publicly reachable — and move here when they are ready to be seen.

```
profile-private            profile (this repository)
  drafts, notes    ──────▶   preview  ──────▶  published
  status: private            status: preview   status: published
```

* **This repository owns the tooling.** Build, validators, generators, schemas,
  and theme live here. The private repository holds content only and reaches
  them through a sibling checkout; its build stops if it ever grows a copy of
  its own.
* **Targets are selected by metadata, not by location.** The public site renders
  `status: published` and nothing else, and fails rather than skips when it
  cannot name a source it must exclude.
* **Promotion is a move, not a copy**, so an article has one authoritative
  source. Because two repositories cannot be written in one transaction, it is a
  saga with a leading side and a defined recovery for every point it can stop at.
* **An article carries its assets with it.** They sit in a directory named after
  its artifact ID next to the source and are addressed relatively, so moving the
  two paths rewrites no reference — see below.

The decisions are ADR-008 (the lifecycle), ADR-009 (private repository
integration), ADR-011 (preview visibility without authentication), and ADR-012
(what the private target renders), all in
[the architecture documentation](https://architecture.dieterbaier.eu). Most of
the workflow is decided and documented; what is built is recorded per rule in
each record's implementation status, rather than implied by the diagram above.

To render the private drafts locally, check the two repositories out as siblings
and run `./gradlew buildSitePrivate` (or `./build.sh buildSitePrivate`) here. The
target lands in `build/site-private`, carries `noindex` on every page, and is
deployed by nothing.

To read a promoted article in the site it will be published into, run
`./gradlew buildSitePreview`. The target lands in `build/site-preview`: the
public site plus every article with `status: preview`, with listings and
navigation generated for that status set, `noindex` on every page, and no
canonical link. It is built from a staged copy of the sources, so it never
changes what `buildSite` renders. Its deployment is
[#79](https://github.com/dieterbaier/profile/issues/79).

### Promoting an article

The binding rules for authors and agents are in
[`ai-contracts/article-promotion.md`](ai-contracts/article-promotion.md); this
section is the overview. Never copy a private article here by hand.

**What stays private.** Every AsciiDoc comment block (`////` … `////`) in the
article and in the `.adoc` fragments of its asset directory is private-only and
is left behind. Line comments (`// …`) are public. Everything else — text and
the other assets — is published as it is. Terms that must never reach public
source are listed in `promotion-private-terms.txt` at the root of the private
repository, not here, because naming them here would publish them.

**1. Check.** Writes to neither repository:

```sh
./gradlew checkArticlePromotion -PpromoteArticles=ART-101-first,ART-102-second
```

Articles that link to each other are named together. The checks build the
cleaned candidate in memory and verify that it collides with no public `id`,
path, or output path, that it validates against this repository's metamodel,
and that it lands as `status: preview` outside `build/site`. Two of them are
narrower than they sound:

* **Private material.** The script removes the comment blocks and then scans
  the source, the sidecar, and every text asset for a fixed set of markers — a
  leftover block delimiter, `TODO(`, a path into `src-content/notes/` — and for
  the terms in `promotion-private-terms.txt`. It does not recognise a private
  remark that is none of these.
* **References.** Every non-optional `include::`, every local `image:`, and
  every `xref:` must resolve in this repository. Includes marked `optional`
  and images with a remote URL (`https://…`) are not checked.

One check stays manual: reading the cleaned text against every source whose
rights are not yours. No command decides whether a paraphrase follows a
protected text too closely.

**2. Promote.** The same checks, then the move:

```sh
./gradlew promoteArticles -PpromoteArticles=ART-101-first,ART-102-second
```

Both tasks run `scripts/article-promotion.rb` (`check` or `promote`) against the
sibling checkout. The saga writes the cleaned article, its sidecar with
`status: preview`, and its asset directory here and stages them. Then, in the
private checkout, it secures the comment blocks and a SHA-256 digest of every
moved file in `src-content/notes/promoted/<id>.adoc` and removes the article.
Nothing is committed or pushed: review the staged changes in both checkouts and
commit the public side first. A run that stopped part-way is finished by
running the same command again — with one exception: if it stopped after
writing the public files but before staging them, the next run refuses, because
the private side is not touched on the strength of untracked files. Review the
written files and stage them (`git add`) or remove them, then run the same
command again.

**3. Publish.** Setting `status: published` in the article's metadata here is a
separate, deliberate change and the author's decision. No script does it. Only
then does the public site render the article.

### Article assets

Everything an article alone needs — images it shows, diagram sources it renders
— goes in a directory named after its artifact ID, next to the article. The
article names that directory once and derives the rest:

```adoc
include::{includesdir}/docheader.adoc[]
:assetsdir: ART-003-doc-as-code
:imagesdir: {assetsdir}
```

An image is then `image::<file>[alt text, role="size-50 left"]`, and a diagram
source is `plantuml::{docfile}/../{assetsdir}/<file>.puml[…]`. The two differ
because the mechanisms differ: an image is a second request the browser makes
against the rendered site, so the file has to be published there; a diagram
source is read from disk while the page is built and never is. `{docfile}`
rather than `{imagesdir}` because asciidoctor-diagram resolves its target
against the project root. The rendered SVG lands in `{imagesdir}` like any other
image, which also stops two articles that use the same diagram name from writing
one file.

Use the `image::` macro rather than an `++++` passthrough block holding a raw
`<img>` tag. A passthrough is copied into the page verbatim, so nothing resolves
its `src`: the rendered site still works, because the page sits next to the
directory, but the editor preview shows a broken image. `role="…"` carries the
CSS classes onto the image block, which is where `.left`, `.size-50` and the
`.mobile-size-*` rules are written to apply.

The build asks `validate-profile-metamodel.rb --list-target-asset-dirs` which
directories a target may publish and copies exactly those, to the position they
hold in the source tree. Every publishing target gets them.

Afterwards `verify-rendered-asset-references.rb` asks each rendered target
whether the files its own pages request are in it. Selection and result fail
independently — assets can be selected correctly and copied to the wrong place —
and no renderer reports the difference, because a missing image reaches the
reader rather than the build.

Two things follow from the naming rule itself:

* **Assets are selected by the same rule as their article.** An article a target
  must not render cannot leave its pictures reachable in that target.
* **Promotion rewrites no reference.** The paths are relative, so the same string
  addresses the source tree and the rendered page in either repository.

What an article does *not* own is addressed through `{includesdir}`: shared site
chrome under `includes/images/`, and a diagram more than one article uses under
`includes/diagrams/`. A shared asset does not move when an article is promoted,
because it was never the article's.

A directory named like an artifact that no article declares is a validation
error rather than a spare file — nothing would copy it, and the symptom would be
broken images with no stated cause.

---

## 🚀 Usage

Available tasks:

- buildSite
- buildSitePreview (public site plus preview articles, not indexable, into `build/site-preview`)
- buildReadme
- buildCVPersonal
- buildArchitecture
- validateArchitectureMetamodel
- generateArchitectureArtifacts
- validateProfileMetamodel
- generateProfileArtifacts
- buildAgentAdapters (regenerates the thin agent adapters from `skills/**/SKILL.md`)
- checkAgentAdapters (fails if the generated agent adapters are stale)
- testAgentAdapters (runs the adapter generator behaviour tests)


- buildAll (builds the main profile outputs at once)
- verifyCvVariants (fails if the personal and the downloadable CV PDF differ beyond the contact block; runs before both PDF tasks)

### Local (with container)

```bash
./build.sh <task>
```
### Local (without container)

```bash
./gradlew <task>
```

---

## 📦 Outputs

| Target                     | Output                          |
|----------------------------|---------------------------------|
| README                     | `build/readme/README.md`        |
| README                     | `build/readme/README.html`      |
| Website                    | `build/site/index.html`         |
| CV (on the website, HTML)  | `build/site/cv.html`            |
| CV (on the website, PDF)   | `build/site/cv.pdf`             |
| Personalized CV (PDF)      | `build/cv/cv.pdf`               |
| Architecture documentation | `build/architecture/index.html` |
| Profile artifact index     | `src-content/profile/generated/profile-artifact-index.adoc` |
| Architecture traceability  | `src-content/docs/arc42/generated/traceability-matrix.adoc` |
| Social network profile texts | `build/socialnetwork/` (not deployed) |
| vutuv reconciliation report | `build/vutuv/report.md` (not deployed) |
| vutuv write plan           | `build/vutuv/plan.md` (not deployed) |
| Contact page QR code       | `build/contact-qr/dieterbaier-contact-qr.png`, deployed as `build/site/assets/contact/` |
| Business card (vCard, QR code) | `build/business-card/` (local only, not deployed) |

Additional needed artifacts are copied during the build process to the according directories.

### Social network profiles

LinkedIn and Sessionize carry the same headline and about texts as the profile.
vutuv (the fediverse profile) holds one headline, one pinned post and one set
of biographies, with no language, so it carries German only: the headline, a
short biography of at most 50 words (`profile_bio_short.adoc`), a medium one of
at most 150 words (`profile_bio_medium.adoc`), the about text as the long one,
and the pinned post (`profile_pinned.adoc`): the lead sentence of the short
profile, a link to the full profile on the website and hashtags. They are
publication targets updated by hand; the build prepares the texts and says
which fields need updating. The profile banner all three show is kept as
`src-content/socialnetwork/banner.jpg`; the website does not use it, so no
target deploys it.

```bash
./gradlew generateSocialNetworkProfiles
```

writes, for each language, the profile slogan (`profile_headline.adoc`, the
line under the name on the home page) as headline, and the professional profile
as the website shows it from "Profil" to the end of the way of working
(`profile_summary.adoc`, `profile_career.adoc`, `profile_workstyle.adoc`) as
about text. Skills matrix, personal commitment, quotes and contact data stay
out. Website, CVs, README and export share these fragments:

```text
build/socialnetwork/
  de/headline.txt   de/about.txt   de/pinned.txt   de/bio_short.txt   de/bio_medium.txt
  en/headline.txt   en/about.txt   en/pinned.txt   en/bio_short.txt   en/bio_medium.txt
  checklist.md
```

`checklist.md` lists per platform, language and field whether the text needs
updating, was last confirmed unchanged, or was never confirmed, with the profile
link and the file to copy. A failed run removes the texts of the previous run
and the checklist says not to copy anything. A confirmation is refused, and the
export removed the same way, when any text no longer matches the sources. After copying a platform's texts,
confirm them:

```bash
./gradlew confirmSocialNetworkProfiles -Ptarget=linkedin   # or sessionize, vutuv; narrow with -Planguage=de -Pfield=about
```

This records the fingerprints in `src-content/socialnetwork/confirmations.yaml`,
which is committed. Nothing else writes that file: a build or a merge is never a
confirmation. The comparison is with the last confirmed state, not with the live
profile, so an edit made directly on a platform goes unnoticed. Platforms, their
field labels, languages, profile links and optional character limits are
configured in `src-content/socialnetwork/targets.yaml`. LinkedIn and
Sessionize document no limit for these fields, so none is set there; check that
the editor accepts each text when copying it. vutuv caps every biography and
the post at 20,000 characters. Its editor shows 50 and 150 words for the short
and the medium biography as guidance only; the profile makes them an upper
bound (`max_words`), and a longer text fails the build.

### vutuv profile reconciliation

The vutuv.de profile is a one-way projection of the public profile (ADR-014,
#181). Its structured fields are read through the vutuv API and compared with
the sources; nothing is written yet (#183):

```bash
./gradlew checkVutuvProfile   # build/vutuv/report.md (not deployed)
```

The report lists, for the headline, the stations, the links, the network
accounts, the skills and the CV publications, what matches, what is new, what
changed, what is only on vutuv and what is ambiguous. The managed fields are
configured in `src-content/socialnetwork/vutuv.yaml`. The token needs the scope
`profile:read` only and comes from `VUTUV_TOKEN` (environment or `.env`) or the
macOS keychain, never from an argument; see
[Set up the vutuv token](docs/howto/vutuv-token.adoc). The report passes the
privacy gate (ADR-013) before it is written. The task runs by hand only, never
in CI.

The headline, the links, the network account (LinkedIn) and the messenger
(Threema) are written from the sources (#184); GitHub, GitLab, Sessionize, the
contact page and the employer's website are website links. The stations of the
CV follow with role, organization, description and years; months on vutuv are
removed, and an imported station without a counterpart is deleted only when
`vutuv.yaml` releases its id (#185). The skills `vutuv.yaml` selects from the
skills matrix become tags, at most the 15 vutuv allows; a tag only on vutuv is
deleted only when `vutuv.yaml` releases it with its name and number of
endorsements, and before new tags are created (#186). The publications the CV
selects follow with title, address, publisher or medium, year and month, and
an article's summary as description; each is assigned by its article ID or
the `id` of an external contribution, and one that leaves the CV selection
stays on vutuv (#187). Every run reads the profile fresh and plans from that read:

```bash
./gradlew syncVutuvProfile           # build/vutuv/plan.md, sends nothing
./gradlew syncVutuvProfile -Papply   # sends the plan with the write token, then writes the report afresh
```

Only proven identities are written; a candidate or an ambiguous entry is
listed to clarify, and an entry only on vutuv is left alone. A source entry
that only resembles a vutuv entry is assigned by `vutuv_id` in `vutuv.yaml`.
The whole plan passes the privacy gate before the first write. A write that
fails or whose outcome is unknown stops the run without repeating anything;
the plan is computed again from a fresh read. While an entry is to clarify, a
run with `-Papply` does not end as a success. The write token (`profile:write`)
is a token of its own, `VUTUV_WRITE_TOKEN` or the keychain item
`vutuv-profile-write`; only `-Papply` uses it, and a plan drops it from its
environment.

### Contact page and QR codes

There are two QR codes, and they hold different things.

**The contact page QR code** encodes the stable address
`https://dieterbaier.eu/contact` (`:contact_url:` in
`src-content/profile/includes/profileLinks.adoc`), which is printed in e-mail
signatures and on slides. The server redirects it to the contact page of each
language (`src-content/theme/.htaccess`). The page lists the released channels
(LinkedIn, Fediverse, Threema, GitHub, GitLab, Sessionize) and shows the QR code.

```bash
./gradlew generateContactQrCode   # build/contact-qr/dieterbaier-contact-qr.png
./gradlew buildSite               # copies it to build/site/assets/contact/, then runs verifySiteContactPage
./gradlew testContactPage         # behaviour tests (features/contact-page.feature)
```

`verifySiteContactPage` runs after every `buildSite`. It fails when a language
page is missing, a released channel is not linked, unreleased contact data
appears, or the QR code does not decode to the stable address. After every site
upload, the CI job `verify-contact-address` requests the live address and passes
only when it ends at `/contact.html` on the same origin (#173).

**The business card QR code** holds a whole vCard, so it works without a
network. It is read from the own CardDAV contact card through an allowlist kept
outside the repository, generated only on request on the host, and never
deployed or uploaded (#172):

```bash
./gradlew generateBusinessCard    # build/business-card/*.vcf and *-qr.png, local only
./gradlew testBusinessCard        # behaviour tests with synthetic contacts only
```

Setup, several cards and the device check are described in
[Generate the business card](docs/howto/business-card.adoc).

---

## 🐳 Docker

This project uses the docker image [ghcr.io/docs-as-code-toolkit/docs-toolbox](https://github.com/docs-as-code-toolkit/docs-toolbox/pkgs/container/docs-toolbox) to have all necessary tools available.

---

## ⚙️ Requirements (without Docker)

* Java 17+ (because the build uses gradle and the [asciidoctor gradle plugin](https://asciidoctor.org/docs/asciidoctor-gradle-plugin/))
* Pandoc (to generate markdown from asciidoc)
* Graphviz (for generating graphics)

---

## 🔧 Build System

The build is implemented using Gradle:

* Custom tasks (e.g. Pandoc integration)
* Architecture metamodel validation and generation from `scripts/validate-metamodel.rb`
* Profile artifact validation and index generation from `scripts/validate-profile-metamodel.rb`
* Asset pipeline (Copy tasks)
* Cleanup (Delete tasks)
* Environment checks

Generated fragments live under `**/generated/` and are reproducible build
output. They are not primary editing surfaces.

The one exception is the standalone article listing pages under
`src-content/profile/site/**/articles/lists/`: they are generated where they are
published, so the ordinary site build renders them. They are ignored by Git and
regenerated by `generateProfileArtifacts` like every other generated file.

---

## 🤖 AI Workflows

Project-local AI instructions start in `AGENTS.md` and then fan out into
AI-agnostic contracts, generic skills, reusable templates, and adapter-specific
metadata.

The baseline project contract is `general-semantic-contracts.md`.

Repeatable AI-assisted work is described with contracts under `ai-contracts/`.
The relevant contracts are:

- `article-summary-pack`: HTML summaries for LinkedIn and Substack
- `write-article`: article drafts and metadata using the repository article template
- `profile-artifact-metadata`: metadata for profile pages, CV content, articles, shorts, project entries, and generated profile indexes

Generic skills live in `skills/`:

- `article-summary-pack`
- `write-article`
- `profile-artifact-maintenance`

Codex-specific metadata lives under `adapters/codex/`. Codex should read
`adapters/codex/README.md` after `AGENTS.md`, `general-semantic-contracts.md`,
and the relevant generic skill.

### 🏗️ CI/CD Pipeline

The CI/CD Pipeline is implemented as GitHub Actions. It uses the same docker image and gradle tasks as you would use locally.

For deploying the site, it is using SFTP.

To enable the pipeline to use personal information (which is included in the documentation or required during deployment), the following secrets and variables must be defined:

    secrets.SITE_EMAIL                # for personal information injected to the content
    secrets.SITE_ADDRESS_NAME
    secrets.SITE_STREET
    secrets.SITE_PLZ
    secrets.SITE_CITY

    secrets.GITLAB_TOKEN              # To be able to deploy the README.md files
    secrets.PROFILE_REPO_TOKEN
    secrets.ARTICLE_COMMENTS_REPO_TOKEN # To synchronize the article ID allowlist after a site deployment

    secrets.SFTP_PASSWORD             # To deploy the website and architecture documentation to the personal webspace
    vars.SFTP_REMOTE_BASE
    vars.SFTP_HOST
    vars.SFTP_PORT
    vars.SFTP_USER
    vars.SITE_BASE_URL                # public HTTPS base URL used to derive canonical links

Credential ownership:

| Name | GitHub Actions scope | Purpose | Required access |
| --- | --- | --- | --- |
| `PROFILE_REPO_TOKEN` | repository secret in `dieterbaier/profile` | Checkout and push the generated README to `dieterbaier/dieterbaier` | Fine-grained GitHub token for `dieterbaier/dieterbaier` with `Contents: Read and write` |
| `ARTICLE_COMMENTS_REPO_TOKEN` | repository secret in `dieterbaier/profile` | Checkout `dieterbaier/profile-artikelkommentare` and push the published article IDs | Fine-grained GitHub token for `dieterbaier/profile-artikelkommentare` with `Contents: Read and write` |
| `GITLAB_TOKEN` | repository secret in `dieterbaier/profile` | Clone and push the generated README to `gitlab.com/brdietdidi/brdietdidi` | GitLab token with repository write access |
| `SFTP_PASSWORD` | `production` environment secret in `dieterbaier/profile` | Upload site and architecture artifacts to the private webspace | SFTP password for the configured deployment user |
| `SITE_*` secrets | `production` environment secrets in `dieterbaier/profile` | Inject private contact data during site/CV generation | Values only, no repository access |
| `SFTP_*` variables | `production` environment variables in `dieterbaier/profile` | Configure SFTP target host, port, user, and remote base path | Non-secret deployment configuration |
| `SITE_BASE_URL` | `production` environment variable in `dieterbaier/profile` | Derive canonical URLs for generated public HTML pages | Non-secret public HTTPS URL; the production build fails when it is missing or invalid |

To renew a credential, or to find out which one failed, see [Rotate deployment credentials](docs/howto/rotate-deployment-credentials.adoc). After a renewal, the `Check credentials` workflow checks all of them without deploying.

The pipeline builds and deploys

- README.md to https://github.com/dieterbaier (has to be improved so it is not fixed)
- README.md to https://gitlab.com/brdietdidi (has to be improved so it is not fixed)
- The profile website (including the cv.pdf, which can be downloaded from the website) to `<vars.SFTP_REMOTE_BASE>/site`
- The architecture documentation to `<vars.SFTP_REMOTE_BASE>/architecture`

Each deployment target has its own GitHub Actions job. This allows a failed target deployment to be re-run without deploying already successful targets again.

---

## 📐 Project Structure

```
.github/
  workflows/
    update-profile.yml  # The CI/CD github action description
    check-credentials.yml # Proves the deployment credentials without deploying
docs/
  howto/                # Operating instructions, e.g. rotating deployment credentials, generating the business card
src-content/
  docs/ 
    arc42/              # Toolkit-style arc42 architecture documentation
    canvas/             # Product and architecture canvases
    doc-*.adoc          # Product-level source documents
  profile/              # Personal profile sources
    cv/
    readme/
    site/
      articles/         # Website articles
        <topic>/
          <slug>.adoc
          <ARTIFACT-ID>/  # Assets that article alone owns; see "Article assets"
    includes/
      diagrams/         # Diagram sources shared by more than one article
    generated/          # Generated profile artifact index
  socialnetwork/        # Social network targets and their confirmed state
  theme/                # The theme for the docs and the profile
metamodel/              # Architecture and profile metadata schemas
scripts/                # Validators and generators
templates/              # ADR, quality scenario, risk, and publication templates
ai-contracts/           # AI-agnostic task contracts
skills/                 # AI-agnostic reusable skills
adapters/               # Agent-specific integration, e.g. Codex metadata
general-semantic-contracts.md

build/                  # Destination for the generated target artifacts
.env-example            # A file that defines the environment variables needed to populate personal information in the documentation. If this file exists as a .env file containing custom values, those values will be used during the build (locally). Of course, the .env file must not be checked in.
```

---

## 🧠 Why this project exists

This project started with a simple problem:

Maintaining a personal profile across multiple platforms is painful and error-prone.

* GitHub personal README
* GitLab personal README
* Personal website
* CV as HTML
* CV as PDF
* Tailored CVs for project applications

All of these share the same core information — but differ in format, level of detail, and audience.

---

### 🎯 Goal

> Maintain **one single source of truth** and generate multiple tailored outputs.

---

### 🧩 Approach

* Write everything in **AsciiDoc**
* Use a **build pipeline** to generate:

    * Website
    * Public CV
    * Private CV (with personal data)
    * README files
* Inject environment-specific data (e.g. contact details; check `.env-example` to get an idea what personal information can be injected via the environment; if you rename `.env-example` to `.env` and insert your personal info, `./build.sh buildCVPersonal` will inject these values into the `build/cv/cv.pdf`) only when needed

---

### 🚀 Result

* No duplication
* No inconsistencies
* Fully automated publishing
* Reproducible builds across environments

---

This project is both:

* a **real-world solution for personal branding**
* and a **technical exploration of documentation as code**


---

## 🛣️ Roadmap

* [ ] Link validation
* [ ] Build verification tests
* [ ] Multi-tenant site generation

---

## 🌐 Live

- Website: https://dieterbaier.eu
- Architecture: https://architecture.dieterbaier.eu

---

## 📄 License

This repository is a combination of **open-source code** and **proprietary content**.

### 🧩 Code & Project Structure
Licensed under the MIT License.

You are free to:
- use, modify, and distribute the code
- reuse the project structure and tooling

### 🔒 Content (Important!)
The content in the following directories is **not open source**:

- `src-content`

This includes:
- personal profile information
- architectural documentation
- written texts and descriptions

👉 This content is **proprietary** and may not be reused, modified, or redistributed without explicit permission.

### 📚 Summary

| Part | License                 |
|------|-------------------------|
| Code & build tooling | [MIT](./LICENSE.md)     |
| Project structure | [MIT](./LICENSE.md)     |
| Personal content | [All rights reserved](./CONTENT_LICENSE.md) |

For details see:

- [LICENSE](./LICENSE.md)
- [CONTENT_LICENSE](./CONTENT_LICENSE.md)
