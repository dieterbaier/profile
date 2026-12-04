# Living documentation for requiring Article metadata in the article tree.
#
# Bridged to: test/profile_article_source_metadata_test.rb (classic Minitest, no
# native BDD runner in this repository). Each scenario maps to a test method
# named after the sanitized scenario title, with Given/When/Then comment anchors
# inside it. Traceability is a reviewer-verifiable convention, not a
# build-enforced link.
#
# Publication is selected by metadata (ADR-008, #77). A file without metadata is
# not an artifact, so no status rule covers it and it was rendered into the
# public target like any other page. Issue #91 closes that gap: in the article
# tree, a source either carries Article metadata or is one of the exceptions
# named in ARTICLE_TREE_NON_ARTICLES.

Feature: Article sources carry metadata
  As the owner of the profile publishing system
  I want every source in the article tree to be an article with metadata
  So that a forgotten sidecar fails the build instead of publishing a draft

  Scenario: An article source without metadata fails validation
    Given an adoc file in the article tree with neither sidecar nor front matter
    When the profile metadata is validated
    Then validation fails naming that file

  Scenario: An article source with a sidecar passes
    Given an article in the article tree with a profile.yaml sidecar
    When the profile metadata is validated
    Then no error names that article

  Scenario: An article source with front matter passes
    Given an article in the article tree whose metadata is front matter
    When the profile metadata is validated
    Then no error names that article

  Scenario: The named exceptions do not fail
    Given the landing page, listing pages, an asciidoctorconfig, and a generated include in the article tree
    When the profile metadata is validated
    Then none of them is reported

  Scenario: An article tree of another language is checked too
    Given an adoc file without metadata in the English article tree
    When the profile metadata is validated
    Then validation fails naming that file

  Scenario: A file inside an article asset directory belongs to its article
    Given an adoc fragment inside the asset directory of an article
    When the profile metadata is validated
    Then it is not reported as a source without metadata

  Scenario: A fragment in an asset directory is rendered by no target
    Given an adoc fragment inside the asset directory of a published and of a preview article
    When the source selection of every target is computed
    Then both fragments are excluded from every target, and the published article is not
