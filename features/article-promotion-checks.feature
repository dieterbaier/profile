# Living documentation for the checks that precede an article promotion.
#
# Bridged to: test/article_promotion_checks_test.rb (classic Minitest, no native
# BDD runner in this repository). Each scenario maps to a test method named after
# the sanitized scenario title, with Given/When/Then comment anchors inside it.
# Traceability is a reviewer-verifiable convention, not a build-enforced link.
#
# ADR-009 makes promotion a move, so the checks have to hold before anything is
# moved. The private-only rule and the list of checks are documented for authors
# and agents in ai-contracts/article-promotion.md. Issue #84.

Feature: Article promotion checks
  As the owner of the profile publishing system
  I want every article checked before it leaves the private repository
  So that nothing private reaches public source and nothing rejected lands there

  Scenario: Comment blocks are removed from the promoted source
    Given a private article with a comment block between two paragraphs
    When the promotion candidate is built
    Then the block is not in the candidate and is kept as private-only material

  Scenario: Line comments travel with the article
    Given a private article with a line comment
    When the promotion candidate is built
    Then the line comment is still in the candidate

  Scenario: An unclosed comment block fails the private-only check
    Given a private article whose comment block is never closed
    When the promotion checks run
    Then private-only-material fails naming the line the block opens on

  Scenario: A private term outside a comment block fails the private-only check
    Given a private term list and an article that uses one of its terms in prose
    When the promotion checks run
    Then private-only-material fails naming the file, the line, and the term

  Scenario: A clean article passes every check
    Given a private article with a sidecar, an asset directory, and a comment block
    When the promotion checks run
    Then every automated check passes

  Scenario: The promoted article lands as preview outside the public target
    Given a private article whose status is private
    When the promotion checks run
    Then the candidate sidecar says preview and status-preview-not-public passes

  Scenario: An image that only resolves privately fails the reference check
    Given a private article asking for an image that is not in its asset directory
    When the promotion checks run
    Then references-resolve fails naming the image

  Scenario: An id the public repository already uses fails before the overlay is written
    Given a public article with the same id as the private article
    When the promotion checks run
    Then targets-free fails naming the id and the public path, and the tree checks are skipped

  Scenario: A public article at the same path fails even with a different id
    Given a public article at the source path of a private article with a different id
    When the promotion checks run
    Then targets-free fails naming the path that already exists

  Scenario: Two articles of one batch with the same target fail
    Given two private articles that would write the same asset path
    When the promotion checks run for both together
    Then targets-free fails naming the path and both ids

  Scenario: A private term in a text asset fails the private-only check
    Given a private article whose PlantUML asset uses a private term in a comment
    When the promotion checks run
    Then private-only-material fails naming the asset file, the line, and the term

  Scenario: An asset in an unsupported format is refused
    Given a private article whose asset directory holds a file of an unsupported format
    When the promotion checks run
    Then private-only-material fails naming the file and the supported formats

  Scenario: Comment blocks in an AsciiDoc fragment stay private
    Given a private article whose AsciiDoc fragment holds a comment block
    When the promotion checks run
    Then the fragment is carried without the block, and the block is kept with the name of its file

  Scenario: An article in the place of the generated listing pages fails before the overlay is written
    Given a private article whose output path lies among the generated listing pages, which do not exist yet
    When the promotion checks run
    Then targets-free fails saying the path is reserved for the generated listing pages

  Scenario: A finding after a removed comment block names the line of the private source
    Given a private article that uses a private term in prose after a comment block
    When the promotion checks run
    Then private-only-material names the line the term has in the private source, not in the cleaned text

  Scenario: An unresolved reference after a removed comment block names the line of the private source
    Given a private article asking for a missing image after a comment block
    When the promotion checks run
    Then references-resolve names the line the image has in the private source, not in the cleaned text
