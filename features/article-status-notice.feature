# Living documentation for the status notice: an article that a target renders
# before it is published says so at the top of the page.
#
# Bridged to: test/profile_status_notice_test.rb (classic Minitest, no native
# BDD runner in this repository). Each scenario maps to at least one automated
# test method named after the sanitized scenario title, with Given/When/Then
# comment anchors inside it. Traceability is a reviewer-verifiable convention,
# not a build-enforced link. A Scenario Outline maps to one test method that
# runs every row of its Examples table.
#
# ADR-011 removes the access boundary in front of the preview target and puts
# this notice in its place. It is a signal, not a control: it restricts nothing.
# Issue #88.

Feature: Article status notice
  As a reader who reaches an article that is not published
  I want the page to say so at the top
  So that I do not take a draft for a finished statement

  Scenario: Preview article shows the preview notice
    Given an article with status preview
    When the status notices are generated
    Then its notice uses the preview wording from the interface terms

  Scenario: Private article shows the private notice
    Given an article with status private
    When the status notices are generated
    Then its notice uses the private wording, which differs from the preview wording

  Scenario: Published article shows no notice
    Given an article with status published
    When the status notices are generated
    Then its status notice file is empty

  Scenario: Notice wording exists in every site language
    Given the interface terms of this repository
    When they are read per language
    Then each language defines a label and a text for every status a target renders before publication

  Scenario: Unfinished article without the notice include fails validation
    Given an article with status preview whose source does not include its status notice
    When the profile metadata is validated
    Then validation fails naming the article and the include line it needs

  Scenario: Missing notice wording fails validation
    Given an article with status private and interface terms without the private notice
    When the profile metadata is validated
    Then validation fails naming the missing interface terms

  Scenario: Notice is generated for the private tree without public generators
    Given a private content root that uses this repository's includes
    When only the status notices are generated for it
    Then each of its articles gets a status notice
    And no generated file is written into the public includes tree

  Scenario Outline: Notice include that Asciidoctor does not run fails validation
    Given an article with status preview whose source mentions the notice include only <where>
    When the profile metadata is validated
    Then validation fails naming the article and the include line it needs

    Examples:
      | where                        |
      | in a line comment            |
      | inside a comment block       |
      | in running text              |
      | as an escaped directive      |

  Scenario Outline: Rendered page shows the notice in its own language
    Given a <status> article in <language> that includes its status notice
    When the status notices are generated and the page is rendered with this repository's interface terms
    Then the page shows the <language> label and text for <status>, fully resolved
    And it shows no text of the other language

    Examples:
      | status  | language |
      | preview | de       |
      | preview | en       |
      | private | de       |
      | private | en       |

  Scenario: Rendered published page carries no notice container
    Given a published article that includes its status notice
    When the status notices are generated and the page is rendered with this repository's interface terms
    Then the page contains no status notice element
