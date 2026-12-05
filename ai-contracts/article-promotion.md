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
| `targets-free` | Asked of the unchanged public checkout, before anything is placed in the temporary copy: no candidate reuses a public `id`, writes over an existing public path, or renders to the output path of a page the public build renders; no candidate renders among the generated listing pages (`articles/lists/*.html`), which are reserved even before they are generated, by the same rule the private validation uses; and no two candidates of one batch share an `id`, a path, or an output path. Writing the copy first would hide exactly these cases. When it fails, the tree checks below are skipped. |
| `contract` | The cleaned article, placed next to the public content, validates against this repository's metamodel: accepted `metadata_version`, no `id` the public repository already uses, relations that resolve here. |
| `references-resolve` | Every non-optional `include::`, every `image:` and every `xref:` resolves inside this repository, not only inside the private one. |
| `status-preview-not-public` | After the move the article has `status: preview` and is excluded from `build/site`. |
| manual | Read the cleaned text against every source whose rights are not yours (for example a manuscript whose rights were transferred to a publisher). No command decides whether a paraphrase follows a protected text too closely. |

Every check except the manual one exits non-zero on failure. Nothing is moved
while one of them fails.

## Promotion

```sh
./gradlew promoteArticles -PpromoteArticles=ART-101-first,ART-102-second
```

The saga from ADR-009, in this order:

1. **Validate.** Every check above runs. A failing check refuses the whole
   batch, and nothing changes in either repository.
2. **Write public.** The cleaned sources, sidecars with `status: preview` and
   asset directories are written here and staged. From now on this repository
   leads.
3. **Remove private.** First the comment blocks, and the list of moved files with the SHA-256 digest of each, are written to
   `src-content/notes/promoted/<id>.adoc` in the private checkout, each with
   the line and heading it stood under, and that note is staged. Only then are
   the articles removed there and the removal staged. The private-only material
   is therefore never only in a file that is already gone.

A run that stops after any step is finished by running the same command again:

| Stopped after | Next run |
|---|---|
| writing the public files, before staging them | refused: the copy is neither staged nor committed. Stage it (`git add`) or remove it, then run again. The private side is not touched on the strength of untracked files. |
| staging the public files, or staging the residual note | recognized as interrupted; only the private side is finished |
| removing the private files | already complete; a file at a path the staged residual note lists is removed only if its content still has the SHA-256 digest the note recorded for it. A different file at that path was made afterwards and is kept and reported. |

In a batch, an article that is already promoted is reported and skipped; it
does not block the others.

Nothing is committed or pushed. Review the staged changes in both checkouts,
then commit and push the public side first.

An `id` that already exists here means one of three things, and the command
tells them apart by content, not by `id`:

| State | Recognized by | Response |
|---|---|---|
| Interrupted promotion | The public files equal the cleaned candidate and are staged or committed | Finish the private side; write nothing here again |
| Real collision | The public `id` belongs to different content | Refuse; nothing changes; the public artifact is named |
| Already promoted | The `id` is here and no longer private | Skip it; refuse when every named article is |
| Leftover private files | The `id` is here, the private source is gone, the public copy is staged or committed, and the staged residual note lists files still present privately with their recorded digest | Remove exactly those files; keep any other file at those paths |
| Unsecured | The `id` is here, the private source is gone, and private files lie at its paths without that secured state | Refuse; nothing is removed, they may be unrelated |

A promotion is not undone by running it backwards. An article promoted by
mistake is removed from this repository like any other public content.

The next step, `status: published`, is a separate change in this repository and
the author's decision.

## After promotion

From the promotion on, the article is edited here and only here. The private
copy is gone; there is nothing left to edit there and nothing to sync back.

The preview phase exists for exactly this: final edits to an article whose raw
source is already public on GitHub. The public site build (`build/site`)
renders only `status: published`, so the article reaches `dieterbaier.eu` once
that status is on `main`. A separate preview target is decided (ADR-008,
ADR-011): `preview.dieterbaier.eu` renders `preview` articles without
authentication, with `noindex` and a visible notice, and nothing on the public
site links to it. It is not built yet (#78, #79). Until it is, a preview
article is reviewed on its branch by rendering it locally.

The stages differ in who can know about the article:

| Stage | Where | Who can know |
|---|---|---|
| private | `profile-private` | nobody; that the article is being written stays private |
| preview | here, any branch | anyone reading the repository's raw source; once the preview target is deployed, also anyone handed its URL |
| published | here, `status: published` on `main` | anyone visiting `dieterbaier.eu` |

Edits after promotion follow the private-only rule in reverse: there is no
private place left in the article. A comment block written here is public like
any other text. Evidence, notes, and review findings for a promoted article
belong in `src-content/notes/` of the private repository, not in the source.
The promotion checks do not run on later edits, so this is the author's
responsibility in review.

Edits after `status: published` on `main` are ordinary content changes.

## Invariants

- The checks write to neither repository. They build the candidate in memory
  and validate it in a temporary copy of the public content root.
- What is checked is what would be moved: the cleaned source, the sidecar with
  the promoted status, and the article's own asset directory.
- The private repository holds no tooling for this. Schema, validator, checks,
  and promotion live here (ADR-009, no second implementation).

## Failure behavior

A failing check names the file and line. Before promotion, fix the article in
the private repository — move the material into a comment block, correct the reference —
and run the checks again. Do not weaken a check to get an article through.
