# Living documentation for the reading time: an article says at its start how
# long it takes to read, estimated from its own text, in the words of its page
# language.
#
# Bridged to: test/profile_reading_time_test.rb (classic Minitest, no native
# BDD runner in this repository). Each scenario maps to at least one automated
# test method named after the sanitized scenario title, with Given/When/Then
# comment anchors inside it. Traceability is a reviewer-verifiable convention,
# not a build-enforced link. A Scenario Outline maps to one test method that
# runs every row of its Examples table.

Feature: Article reading time
  As a reader of an article
  I want to see how long it takes to read before I start
  So that I can decide whether to read it now or later

  Scenario Outline: Rendered article shows its reading time in the author line
    Given a <language> article of <words> words of prose
    When the reading time includes are generated and the page is rendered with this repository's includes
    Then the author line ends with "<shown>"

    Examples:
      | language | words | shown           |
      | de       | 1000  | 5 Min. Lesezeit |
      | en       | 1000  | 4 min read      |
      | de       | 10    | 1 Min. Lesezeit |

  Scenario: Markup and verbatim blocks do not count as reading
    Given an article whose text holds comments, attribute entries, block attributes, a listing and a diagram source
    When its words are counted for the reading time
    Then only the words of its prose are counted

  Scenario: The reading time leaves the article source untouched
    Given a translation whose recorded digest matches its original
    When the reading time includes are generated
    Then the translation is not reported as outdated

  Scenario: A page that is not an article shows no reading time
    Given a profile page
    When the reading time includes are generated and the page is rendered with this repository's includes
    Then the page contains no reading time
