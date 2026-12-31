# Living documentation for the CV section "Ausgewählte Veröffentlichungen"
# (issue #154): a curated selection in src-content/profile/cv/publications.yaml,
# filled up from the article metadata, generated once per CV language into
# includes/generated/cv/publications-<lang>.adoc and included by the HTML and the
# PDF CV alike.
#
# Bridged to: test/profile_cv_publications_test.rb (classic Minitest, no native
# BDD runner in this repository). Each scenario maps to at least one automated
# test method named after the sanitized scenario title, with Given/When/Then
# comment anchors inside it.

Feature: Selected publications in the CV
  As someone reading my CV
  I want a short, maintained list of my most relevant publications
  So that I can see what I write about without searching the website

  Scenario: Curated entries appear in the maintained order
    Given a selection naming two published articles, the older one first
    When the CV publications are generated
    Then the older article is listed before the newer one

  Scenario: An external contribution shows title, medium, issue, and link
    Given a selection naming an officially published external contribution
    When the CV publications are generated
    Then its entry links the title to its URL and names the medium and the issue

  Scenario: Free places are filled with the newest published articles up to five
    Given a selection with one article and seven further published articles
    When the CV publications are generated
    Then the list shows the selected article followed by the four newest further articles

  Scenario: Filling uses only documented publication dates
    Given no selection, a published article with a recent creation date but no publication date, and an older article with a publication date
    When the CV publications are generated
    Then only the article with a publication date is listed

  Scenario: A selected article without a publication date is listed without a date
    Given a selection naming a published article that has no publication date
    When the CV publications are generated
    Then its entry names the website but no date

  Scenario: Fewer suitable articles leave the list shorter
    Given no selection and two published articles
    When the CV publications are generated
    Then the list shows exactly those two articles

  Scenario: Series overviews are skipped when filling
    Given a published series overview that is the newest article and an older published article
    When the CV publications are generated
    Then only the older article is listed

  Scenario: A contribution appears at most once
    Given a selection naming the same article twice and the same external URL twice
    When the CV publications are generated
    Then each of them is listed once and the filling does not repeat the article

  Scenario: Published translations share one place and the CV language wins
    Given a German article and its published English translation, the English one selected
    When the CV publications are generated for German and for English
    Then each CV lists the variant in its own language, and only one of the two

  Scenario: Drafts and previews stay out even when selected
    Given a selection naming a draft article and a preview article
    When the CV publications are generated
    Then neither article is listed and validation warns that they are not published

  Scenario: An external contribution appears only after its official publication
    Given external contributions without a publication date and with a future one
    When the CV publications are generated before that date and on it
    Then they are left out before and the dated one is listed from its date on

  Scenario: An invalid selection is reported by validation
    Given a selection with an unknown article ID, an external entry without a URL, and external ids that are malformed or taken
    When the profile metadata is validated
    Then validation reports each of these entries

  Scenario: Nothing to show writes no section
    Given no selection and no published article
    When the CV publications are generated
    Then the CV fragment contains no heading

  Scenario: The section is generated for every CV language
    Given a CV in German and in English
    When the CV publications are generated
    Then each language gets its own fragment
