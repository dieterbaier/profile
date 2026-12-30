# Living documentation for the privacy gate on known private contact values.
#
# Bridged to: test/privacy_gate_test.rb (classic Minitest, no native BDD runner
# in this repository). Each scenario maps to a test method named after the
# sanitized scenario title, with Given/When/Then comment anchors inside it.
#
# Every value in these scenarios is synthetic. Issue #174, ADR-013.

Feature: Privacy gate for private contact data
  As the owner of the profile
  I want the publication to stop when a known private contact value is in it
  So that my home address, phone number and personal e-mail address are passed on only deliberately

  Scenario: A private value is found in the forms a page writes it in
    Given private values for e-mail, phone and address
    When pages carry them as entities, percent-encoded, in another case, with other separators, with the country code or with a shortened street
    Then each of them is reported with its category
    And a tab, a narrow no-break space, a thin space, a dash or a line break hides no number

  Scenario: Released data is not a finding
    Given private values for e-mail, phone and address
    When a page carries other e-mail addresses, dates, numbers and the address of the legal notice
    Then nothing is reported

  Scenario: A private value in a PDF is found in its text, metadata and links
    Given a PDF carrying one private value in its text, one in its metadata and one in a link
    When the target is checked
    Then each is reported with the part of the PDF it is in

  Scenario: A private value in a QR code is found
    Given a PNG with a QR code that encodes a private value
    When the target is checked
    Then the QR code content is reported

  Scenario: The report names file, scope and category but never the value
    Given a target with private values in a page and a PDF
    When the check runs from the command line
    Then it fails, and its output names the files, scopes and categories and contains none of the values

  Scenario: A file name that holds a private value is reported without the name
    Given a target and a commit with a file whose name or extension holds a private value, in a target directory whose name holds one
    When the target and the push are checked from the command line, with and without a label, and a file cannot be read
    Then the file is reported under a placeholder, and no output contains the value or the error message of the failed read

  Scenario: An artifact the check cannot read stops the publication
    Given a target with a file of an unknown type, an unreadable PDF and a contact card
    When the target is checked
    Then each is reported as not checkable and the check fails

  Scenario: A missing configuration fails where it is required
    Given no private values are configured
    When the check runs with and without REQUIRE_PRIVACY_CHECK
    Then it fails in the publication pipeline and reports itself skipped elsewhere

  Scenario: A private value that is also released is refused as configuration
    Given a private address equal to the address of the legal notice
    When the check runs
    Then it fails on the configuration without printing the value

  Scenario: Every published target is checked before it is deployed
    Given the build and the deployment workflow
    When the tasks that render a published target and the job that builds them are read
    Then each target is finalized by its privacy check, and the job requires the check and holds the values

  Scenario: Private values are not available to pull request code
    Given the deployment workflow
    When the jobs that run for a pull request are read
    Then none of them references the privacy values, and the job that holds them never runs for a pull request

  Scenario: The CI artifact holds only the published targets
    Given the deployment workflow
    When the uploaded paths are read
    Then they are exactly the targets the deploy jobs publish

  Scenario: A push with a private value or an unreleased address is refused
    Given a repository with a commit whose file holds a private value, and one whose co-author address is not released
    When the pre-push check runs for them
    Then the push is refused, naming the commits and categories but not the values

  Scenario: A push with released addresses and no private value passes
    Given a repository whose commits use released addresses only
    When the pre-push check runs for them
    Then the push is accepted

  Scenario: Content that first appears in a merge commit is checked
    Given a merge commit that adds a private value which neither parent holds
    When the pre-push check runs for it
    Then the push is refused, naming the merge commit

  Scenario: A new branch is checked against the remote it is pushed to
    Given a commit with a private value that another remote already holds, but not the target remote
    When a new branch with it is pushed to the target remote
    Then the commit is checked and the push is refused, while history the target remote holds is not checked again
