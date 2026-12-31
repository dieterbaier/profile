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
# managed fields differ. Only a proven identity counts as a match; a likeness
# is a candidate to clarify. Writing is in features/vutuv-sync.feature. Issues #183 and #187, parent #181,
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

  Scenario: An inconsistent read stops the check
    Given a report of an earlier check and a vutuv stub with an entry that has a missing field, a missing nullable key or a duplicate id
    When the profile is checked
    Then the check fails naming section, position and key, and no report is left
    And a profile without headline_markdown and a repeated cursor stop it as well

  Scenario: A value in an unsupported form stops the check
    Given a report of an earlier check and an entry whose address or date has an unsupported form
    When the profile is checked
    Then the check fails naming section, position and key, not the value, and no report is left
    And a publication without address and date is read

  Scenario: An address keeps its fragment and a trailing slash below the root
    Given source links to two fragments of one page and to a path, vutuv holds one fragment and the path with a trailing slash
    When the profile is checked
    Then only the same fragment matches, the other fragment is a different address
    And a trailing slash below the root is a candidate, at the root it is the same address

  Scenario: A run that fails before reading leaves no report
    Given a report of an earlier check and a missing configuration, an invalid one or no token
    When the run starts
    Then it fails and no report is left

  Scenario: An empty source inventory stops the check
    Given a report of an earlier check and sources without any station
    When the profile is checked
    Then the check fails naming the section, and no report is left

  Scenario: The token goes to the production API only
    Given configured addresses other than the production API
    When the production client is built for them
    Then it is refused before the token is even looked up, so no request can carry it
    And the production address is accepted

  Scenario: An entry several remote entries could be is reported as ambiguous
    Given a station that two remote entries of the same organization could be
    When the profile is checked
    Then the station is reported as ambiguous with both remote ids, not matched

  Scenario: Fields are compared by meaning, not by raw JSON
    Given a link that vutuv holds over http, a tag in another case and the same headline
    When the profile is checked
    Then the link over http is a candidate to clarify, not a proven change; the tag and the headline match

  Scenario: A likeness is reported as a candidate, not as a match
    Given a remote station of an organization whose name only contains the source's, and a link that differs in the case of its path
    When the profile is checked
    Then the station is a candidate to clarify, not a match or a change
    And the link with another path case is a different link, the host case is not a difference

  Scenario: Entries only on vutuv are reported and left alone
    Given a remote tag no source names
    When the profile is checked
    Then it is reported as only on vutuv and not to be touched

  Scenario: A private value in the report stops it
    Given a remote entry that carries a synthetic private e-mail address
    When the profile is checked
    Then the check fails naming the category, not the value, and writes no report
    And a missing privacy configuration fails the check as well

  Scenario: A value of the configuration never reaches an error message
    Given the real sources, with a synthetic private phone number pasted as the vutuv_id of an assignment
    When the profile is checked
    Then the check stops before the read, naming the assignment by its key and position, not by its value
    And any other message that would show a private value names only its category
    And with a privacy configuration of only some categories, the message is not shown, only the diagnosis of the gate
    And a managed link that is no mapping stops the run by its key and position, not by its value

  Scenario: A failed request names status and path, never the token or the body
    Given a server that rejects the token with a body
    When the client reads from it
    Then the error names the status and the path and holds neither the token nor the body

  Scenario: The public sources map onto the managed fields
    Given the public German profile sources
    When they are read for vutuv, the CV selection replaced by one publication and its assignments left out
    Then the headline is the profile slogan, every station has years only, and a publication keeps its source, title, address, publisher, year, month and summary
    And a station without a description file has none, as the owner decided for "Lass uns lesen"
    And every station is identified by its directory, and an assignment names one vutuv entry, a station assigned twice fails; a new station needs none
    And the real CV selection is read with the real assignments, each naming one vutuv entry; a new publication needs none
    And LinkedIn is the one network account, code forges are website links, Threema is a messenger
    And a timeframe that holds no years fails rather than being guessed
    And a description file that is named but missing fails rather than becoming no description

  Scenario: The industries of the skills matrix are no tags
    Given the real skills matrix and the real configuration without its selection of tags
    When the tags are read
    Then no skill of the industries group is a tag, every other skill is
    And excluding a group the matrix does not have fails

  Scenario: The selected skills are the tags
    Given the real skills matrix and the owner's selection in the real configuration
    When the tags are read
    Then they are the 15 selected skills, a compound named as its tag on vutuv, every other by its name in the matrix
    And a name is read in the form vutuv stores it, without the hashtag sign and with single spaces
    And a selection naming no skill, an excluded one, two names vutuv links to one tag, a name vutuv refuses, or more than vutuv allows fails

  Scenario: The publications are the CV's own selection
    Given a profile with a published German article, its English translation, a draft, an external contribution, and a selection naming all four
    When the publications are read for vutuv through the CV's own selection
    Then they are what the German CV lists: the German variant once, no draft
    And each is identified by its source and carries the CV's publisher or medium, year and month, and an article its summary
    And one publication assigned, the newly selected one without an assignment, is read as it is, without anything on vutuv
    And an assignment of a source outside the selection is kept, and its entry is taken for every other publication
    And an unknown source, a source assigned twice and an entry assigned twice fail
    And an external contribution without an id is still read, by its address only and without a source
