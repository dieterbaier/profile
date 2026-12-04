# Living documentation for promoting a private article into this repository.
#
# Bridged to: test/article_promotion_test.rb (classic Minitest, no native BDD
# runner in this repository). Each scenario maps to a test method named after
# the sanitized scenario title, with Given/When/Then comment anchors inside it.
# Traceability is a reviewer-verifiable convention, not a build-enforced link.
#
# ADR-009 defines the saga: validate, write public, remove private, with the
# public repository leading from its first write. Issue #85 distinguishes the
# three states an existing public id can mean. The checks are
# article-promotion-checks.feature.

Feature: Article promotion
  As the owner of the profile publishing system
  I want one command that moves a private draft in as a preview
  So that promoting an article is one reviewed step instead of a sequence to remember

  Scenario: A valid private article is moved in as preview
    Given a private article with a comment block and an image, and no public article with its id
    When it is promoted
    Then the public checkout stages the article with status preview and without the block
    And the private checkout stages its removal and keeps the block in a residual note
    And the private content root survives its last article
    And nothing is committed in either checkout

  Scenario: An article that fails a check moves nothing
    Given a private article that uses a private term in its prose
    When it is promoted
    Then the promotion is refused naming the failed check and neither checkout changes

  Scenario: A missing sibling checkout is refused
    Given no private checkout at the named path
    When it is promoted
    Then the promotion is refused naming the path and the public checkout does not change

  Scenario: An interrupted promotion is resumed
    Given a private article whose cleaned candidate is already in the public checkout
    When it is promoted
    Then the private side is finished and nothing new is written to the public checkout

  Scenario: A real collision is refused
    Given a public article holding the id of a different private article
    When it is promoted
    Then the promotion is refused naming the public artifact and neither checkout changes

  Scenario: A completed promotion is refused
    Given an article that is public and no longer private
    When it is promoted
    Then the promotion is refused as already promoted and neither checkout changes

  Scenario: A run stopped after any step is finished by the next run
    Given a promotion that stopped after staging the public side, after staging the residual note, or after removing the private files
    When it is promoted again
    Then the article ends in the same state as after an uninterrupted run

  Scenario: An unstaged public copy does not let the private side be removed
    Given a promotion that stopped after writing the public files but before staging them
    When it is promoted again
    Then it is refused until the public copy is staged, and the private article is still there

  Scenario: Files left in the private checkout after the source is gone are removed
    Given a promoted article whose sidecar is still in the private checkout
    When it is promoted again
    Then the leftover file is removed and the removal is staged

  Scenario: An already promoted article does not block the rest of a batch
    Given a batch of an already promoted article and a fresh one
    When it is promoted
    Then the fresh article is moved and the promoted one is reported as skipped

  Scenario: A private file at a public path is not removed without a secured promotion state
    Given a public article copy that is not staged, a private asset at one of its paths, and no residual note
    When the article is promoted
    Then it is refused and both checkouts stay unchanged

  Scenario: A resumed run removes only what the staged residual note lists
    Given a promoted article whose staged residual note lists its files, and an unrelated private file in its asset directory
    When it is promoted again after the sidecar was restored
    Then the sidecar is removed and the unrelated file stays

  Scenario: A new private file at a promoted path is kept
    Given a completed promotion, and a new private file with other content at one of its asset paths
    When it is promoted again
    Then the new file is kept and reported, and nothing is removed
