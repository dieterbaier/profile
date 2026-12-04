# Living documentation for keeping build state out of a rendered target.
#
# Bridged to: test/target_build_state_test.rb (classic Minitest, no native BDD
# runner in this repository). Each scenario maps to a test method named after the
# sanitized scenario title, with Given/When/Then comment anchors inside it.
# Traceability is a reviewer-verifiable convention, not a build-enforced link.
#
# The upload step keeps hidden files so that .htaccess reaches the server. A
# renderer cache in a hidden directory of the output tree travels the same way,
# and no job fails over it. Issue #139.

Feature: No build state in a rendered target
  As the owner of the profile publishing system
  I want every rendered target checked for build state
  So that a renderer cache never reaches the webspace with the pages

  Scenario: A target with pages and htaccess is accepted
    Given a target holding pages, assets, and a .htaccess
    When the target is checked
    Then nothing is reported

  Scenario: A diagram cache in the target is reported
    Given a target holding a .asciidoctor directory below a page
    When the target is checked
    Then that directory is reported by its path in the target

  Scenario: A cache directory is reported once
    Given a target holding a .asciidoctor directory with nested directories
    When the target is checked
    Then only the outermost .asciidoctor directory is reported
