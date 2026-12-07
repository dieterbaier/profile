# Living documentation for the AI assistance badge: an article whose writing AI
# took part in says so next to its author line, in its own words, and links to
# the explanation on the legal page of its language.
#
# Bridged to: test/profile_ai_assistance_test.rb (classic Minitest, no native
# BDD runner in this repository). Each scenario maps to at least one automated
# test method named after the sanitized scenario title, with Given/When/Then
# comment anchors inside it. Traceability is a reviewer-verifiable convention,
# not a build-enforced link. A Scenario Outline maps to one test method that
# runs every row of its Examples table.
#
# The rendered site is checked as well: verifySiteAiAssistanceBadges asks
# build/site after every buildSite run.

Feature: Article AI assistance badge
  As a reader of an article
  I want to see whether and how AI took part in writing it
  So that I can weigh the text knowing how it was made

  Scenario Outline: Rendered article shows its own wording linked to the legal page of its language
    Given a <language> article whose metadata declares how AI took part in writing it
    When the AI assistance includes are generated and the page is rendered with this repository's includes
    Then the page shows that wording next to the author line
    And the badge links to the AI section of the <language> legal page

    Examples:
      | language |
      | de       |
      | en       |

  Scenario: Article without a declaration shows no badge
    Given an article whose metadata declares no AI assistance
    When the AI assistance includes are generated and the page is rendered with this repository's includes
    Then the page contains no AI assistance badge

  Scenario: Declaring AI assistance leaves the article source untouched
    Given a translation whose recorded digest matches its original
    When AI assistance is declared on the original
    Then the translation is not reported as outdated

  Scenario: AI assistance outside an article fails validation
    Given a profile page whose metadata declares AI assistance
    When the profile metadata is validated
    Then validation fails naming the page and the field

  Scenario: AI assistance over several lines fails validation
    Given an article whose AI assistance wording spans two lines
    When the profile metadata is validated
    Then validation fails naming the article and the field

  Scenario: Legal page of every site language carries the AI section
    Given the legal pages of this repository
    When they are read per language
    Then each one has a section with the anchor the badge links to

  Scenario Outline: Rendered target with a wrong badge fails the check
    Given a rendered article whose badge <fault>
    When the rendered target is checked
    Then the check names the page and what is wrong

    Examples:
      | fault                                            |
      | is missing although the article declares one     |
      | shows other wording than the article declares    |
      | links to the legal page of another language      |
      | links to a section the legal page does not have  |
      | appears although the article declares none       |

  Scenario: Rendered target with matching badges passes the check
    Given a rendered article whose badge shows its wording and links to the AI section of its language
    When the rendered target is checked
    Then the check reports nothing
