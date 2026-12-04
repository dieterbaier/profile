# AI Contract: Article Promotion

## Purpose

Move an article from `dieterbaier/profile-private` into this repository so that
it can be reviewed and later published, without anything private reaching
public source.

Promotion is a move, not a copy (ADR-009): afterwards the article has exactly
one authoritative source, here. It lands with `status: preview` and is not
rendered into `build/site` until a separate, deliberate change sets
`status: published` (ADR-008: private → preview → published).

This contract applies to authors and to agents alike. An agent that writes,
reviews, or promotes an article follows the private-only rule below exactly as
an author does.

## The private-only rule

**Every AsciiDoc comment block in an article is private-only** — in its
source and in every `.adoc` fragment of its own asset directory, because a
fragment becomes article text through `include::`.

```asciidoc
////
Anything here stays in profile-private: evidence, sources, notes on what was
taken from which manuscript, review findings, open questions.
////
```

- A comment block (`////` … `////`, or a longer run of slashes closed by the
  same run) never reaches the public repository. Promotion removes it from what
  is moved and leaves it behind in the private repository.
- **Line comments (`// …`) are public.** They travel with the article and are
  readable in public source. Use them only for technical notes about the
  source itself, such as why an attribute is set.
- There is no other marking. A private remark outside a comment block is
  published with the article — write it into a block, or do not write it in
  the article.
- **Every other asset is public, entirely.** Promotion carries an article's
  own asset directory in these formats only: AsciiDoc fragments `.adoc`
  (comment blocks removed, as above), other text `.puml .plantuml .iuml .dot
  .svg .txt .csv .json .yaml .yml`, and images `.webp .png .jpg .jpeg .gif
  .avif .ico`, which are carried unchanged. Text assets other than `.adoc` have
  no private-only marking: a comment in a PlantUML or SVG file is published.
  Every text asset is checked for private markers and terms like the article.
  A file in any other format stops the promotion.
- Repository-specific terms that must never appear in public source (a
  contract partner, a manuscript file, a private branch) are listed one per
  line in `promotion-private-terms.txt` at the root of the private repository.
  The list lives there because naming those terms in this public repository
  would publish them. Keep the entries specific: a term that also occurs in
  legitimate prose blocks that prose.

## Checks

Run before any promotion, against exactly the content that would be written:

```sh
./gradlew checkArticlePromotion -PpromoteArticles=ART-101-first,ART-102-second
# equivalent without Gradle, minus the first check:
ruby scripts/article-promotion.rb check --private-root ../profile-private ART-101-first ART-102-second
```

Articles that link to each other are promoted together, in one run.

| Check | Reason |
|---|---|
| `no-second-implementation` | ADR-009: the private repository holds content only. `checkPrivateCheckout`, which the Gradle task depends on. |
| `private-only-material` | Comment blocks are removed; afterwards no delimiter, no `TODO(`, no path into `src-content/notes/`, and no term from `promotion-private-terms.txt` may remain in the source, the sidecar, or any text asset of the article. An unclosed comment block fails, because it cannot be cleaned unambiguously, and so does an asset in a format promotion does not carry. |
| `targets-free` | Asked of the unchanged public checkout, before anything is placed in the temporary copy: no candidate reuses a public `id` or writes over an existing public path, and no two candidates of one batch share an `id` or a path. Writing the copy first would hide exactly these cases. When it fails, the tree checks below are skipped. |
| `contract` | The cleaned article, placed next to the public content, validates against this repository's metamodel: accepted `metadata_version`, no `id` the public repository already uses, relations that resolve here. |
| `references-resolve` | Every non-optional `include::`, every `image:` and every `xref:` resolves inside this repository, not only inside the private one. |
| `status-preview-not-public` | After the move the article has `status: preview` and is excluded from `build/site`. |
| manual | Read the cleaned text against every source whose rights are not yours (for example a manuscript whose rights were transferred to a publisher). No command decides whether a paraphrase follows a protected text too closely. |

Every check except the manual one exits non-zero on failure. Nothing is moved
while one of them fails.

## Invariants

- The checks write to neither repository. They build the candidate in memory
  and validate it in a temporary copy of the public content root.
- What is checked is what would be moved: the cleaned source, the sidecar with
  the promoted status, and the article's own asset directory.
- The private repository holds no tooling for this. Schema, validator, checks,
  and promotion live here (ADR-009, no second implementation).

## Failure behavior

A failing check names the file and line. Fix the article in the private
repository — move the material into a comment block, correct the reference —
and run the checks again. Do not weaken a check to get an article through.
