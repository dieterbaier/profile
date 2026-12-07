# Living documentation for the preview target, build/site-preview.
#
# Bridged to two files, because the rules live in two places (classic Minitest,
# no native BDD runner in this repository). Each scenario maps to a test method
# named after the sanitized scenario title, with Given/When/Then comment anchors
# inside it. Traceability is a reviewer-verifiable convention, not a
# build-enforced link.
#
#   test/profile_preview_target_test.rb   - selection, listings, navigation, and
#                                           the result checks of the target
#   test/site_metadata_injector_test.rb   - noindex and canonical links on the
#                                           rendered pages
#
# The rules come from ADR-008 and ADR-011, issue #78. The preview target is the
# public site plus the articles promoted for review, built from this repository
# alone. It is served without authentication, so what keeps it from passing for
# the public site is metadata on every page: a robots noindex tag and no
# canonical link, which would point at the public site and make the preview
# claim to be the public page.
#
# Its listings and navigation are generated for its own status set into a
# staged copy of the sources, never into the tree the public target is rendered
# from. That is what leaves build/site byte-identical when both targets are
# built in one run; the build itself is compared by hand, as recorded in the
# pull request, because a scenario that runs Gradle twice is not one this suite
# can afford on every change.

Feature: Preview site target
  As the owner of the profile publishing system
  I want a preview site built from previewable articles
  So that I can read an article in its rendered form and hand it to a reviewer before deciding to publish it

  Scenario: The preview target renders preview and published articles
    Given a preview article and a published article
    When the preview article selection is computed
    Then neither of their sources is excluded from the preview target

  Scenario: An article of any other status is kept out of the preview target
    Given articles with the statuses draft, proposed, reviewed, private, archived, and deprecated
    When the preview article selection is computed
    Then every one of their sources is excluded from the preview target

  Scenario: Listings and navigation of the preview target offer preview articles
    Given a published article and a preview article sharing a tag
    When the article listings and navigation are generated for the preview target
    Then the preview article appears in the listings, on its tag page, and among the related articles

  Scenario: A series link to a part the preview target does not render is left out
    Given a preview article whose previous part is published and whose next part is still a draft
    When the article navigation is generated for the preview target
    Then it links the published part and not the draft

  Scenario: Generating for the preview target leaves the public tree untouched
    Given a public tree whose listings were generated for the public target and a staged copy of it
    When the listings and navigation are generated for the preview target in the staged copy
    Then the public tree is unchanged and still lists the published article only

  Scenario: Output of an article the preview target must not carry is reported
    Given a rendered preview target holding the page of a draft
    When the rendered preview target is checked
    Then the draft's page is reported

  Scenario: A preview target that lacks an article it must carry is reported
    Given a rendered preview target holding the published article but not the preview article
    When the rendered preview target is checked for completeness
    Then the missing page of the preview article is reported

  Scenario: A complete preview target is accepted
    Given a rendered preview target holding the pages of its preview and published articles
    When the rendered preview target is checked for completeness
    Then nothing is reported

  Scenario: A marked preview target passes the indexing check
    Given a rendered target whose pages were marked as not indexed
    When the target is checked for indexing metadata
    Then nothing is reported and the check succeeds

  Scenario: A page without the robots tag is reported
    Given a rendered target in which one page was written after the marking
    When the target is checked for indexing metadata
    Then that page is reported as lacking the robots noindex tag and the check fails

  Scenario: A page carrying a canonical link is reported
    Given a marked target in which one page carries a canonical link again
    When the target is checked for indexing metadata
    Then that page is reported as carrying a canonical link

  Scenario: A page without a head is reported
    Given a rendered target holding an HTML file without a head
    When the target is checked for indexing metadata
    Then that file is reported, because it has no place for the robots tag
