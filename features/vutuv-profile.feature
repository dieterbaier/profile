# Living documentation for the read-only reconciliation of the vutuv.de profile
# with the public profile sources.
#
# Bridged to: test/vutuv_profile_test.rb (classic Minitest, no native BDD runner
# in this repository). Each scenario maps to a test method named after the
# sanitized scenario title, with Given/When/Then comment anchors inside it.
# Traceability is a reviewer-verifiable convention, not a build-enforced link.
#
# The profile sources are leading; vutuv is a one-way projection of them,
# triggered by hand (ADR-014). This slice only reads: it reports how the
# managed fields differ. Writing follows in #184. Issue #183, parent #181,
# quality scenario QS-008. The tests run against a stub, never against vutuv.

Feature: The vutuv profile is reconciled with the profile sources without writing
  As the owner of the profile
  I want to see how my vutuv profile differs from the public profile sources
  So that I can check mapping and matching on real data before anything is written

  Scenario: A check reads and writes nothing to vutuv
    Given a vutuv stub with a profile of the configured account
    When the profile is checked
    Then every request to the stub is a GET
    And the HTTP client offers no method that writes

  Scenario: A token of another account stops the check before anything is compared
    Given a vutuv stub whose token belongs to another account
    When the profile is checked
    Then the check fails naming the configured account, reads nothing beyond the profile, and leaves no report

  Scenario: An incomplete read stops the check and removes an earlier report
    Given a report of an earlier check
    And a vutuv stub whose section returns fewer entries than its total
    When the profile is checked
    Then the check fails naming the section and no report is left

  Scenario: An entry several remote entries could be is reported as ambiguous
    Given a station that two remote entries of the same organization could be
    When the profile is checked
    Then the station is reported as ambiguous with both remote ids, not matched

  Scenario: Fields are compared by meaning, not by raw JSON
    Given a link that vutuv holds over http, a tag in another case and the same headline
    When the profile is checked
    Then the link is the same entry with a changed address, the tag and the headline match

  Scenario: Entries only on vutuv are reported and left alone
    Given a remote tag no source names
    When the profile is checked
    Then it is reported as only on vutuv and not to be touched

  Scenario: A private value in the report stops it
    Given a remote entry that carries a synthetic private e-mail address
    When the profile is checked
    Then the check fails naming the category, not the value, and writes no report
    And a missing privacy configuration fails the check as well

  Scenario: A failed request names status and path, never the token or the body
    Given a server that rejects the token with a body
    When the client reads from it
    Then the error names the status and the path and holds neither the token nor the body

  Scenario: The public sources map onto the managed fields
    Given the public German profile sources
    When they are read for vutuv
    Then the headline is the profile slogan, every station has years only, and the publications are the CV's selection
    And a timeframe that holds no years fails rather than being guessed
