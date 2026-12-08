# Living documentation for keeping the two CV PDFs alike.
#
# Bridged to: test/cv_variants_test.rb (classic Minitest, no native BDD runner in
# this repository). Each scenario maps to a test method named after the
# sanitized scenario title, with Given/When/Then comment anchors inside it.
# Traceability is a reviewer-verifiable convention, not a build-enforced link.
#
# The CV is rendered twice: the downloadable PDF with a cover picture, and a
# personal PDF with postal address and phone number. Nothing else is meant to
# differ. The personal variant had shown the long project format for years
# without anyone choosing it, because a condition on `cvprint` decided more than
# the contact block. Issue #160.

Feature: Both CV PDFs show the same content
  As the owner of the profile
  I want the personal and the downloadable CV compared before they are rendered
  So that only the contact block and the cover picture can tell them apart

  Scenario: Variants that differ only in the contact block are accepted
    Given a CV whose contact block shows the address only in the personal variant
    When the variants are compared
    Then nothing is reported

  Scenario: Content that depends on the personal variant is reported
    Given a CV that shows a paragraph only in the personal variant
    When the variants are compared
    Then that paragraph is reported with the variant that has it

  Scenario: An attribute outside the allowed set is reported
    Given a CV that sets a layout attribute only in the personal variant
    When the variants are compared
    Then that attribute is reported by its name

  Scenario: A page break that depends on the variant is reported
    Given a CV with a page break only in the downloadable variant
    When the variants are compared
    Then the page break is reported

  Scenario: Content that depends on the value of the switch is reported
    Given a CV that shows a paragraph only when cvprint is set to true
    When the variants are compared
    Then that paragraph is reported with the variant that has it

  Scenario: Images that differ between the variants are reported
    Given a CV that shows a different image in each variant outside the cover
    When the variants are compared
    Then both images are reported by their target

  Scenario: A second boundary between the two loads is not a difference
    Given an unchanged CV and a clock that moves on by a second at every reading
    When the variants are compared
    Then nothing is reported
