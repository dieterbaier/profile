# Living documentation for writing the headline, the links, the network
# accounts and the messengers of the vutuv.de profile from the public profile
# sources.
#
# Bridged to: test/vutuv_sync_test.rb (classic Minitest, no native BDD runner
# in this repository). Each scenario maps to a test method named after the
# sanitized scenario title, with Given/When/Then comment anchors inside it.
# Traceability is a reviewer-verifiable convention, not a build-enforced link.
#
# The profile sources are leading; vutuv is a one-way projection of them,
# triggered by hand (ADR-014). Every run reads fresh and plans from that read;
# only -Papply writes. Issue #184, parent #181, quality scenarios QS-007 and
# QS-008. The tests run against a stub, never against vutuv.

Feature: The vutuv headline, links, network accounts and messengers follow the profile sources
  As the owner of the profile
  I want to bring the headline, the links, the network accounts and the messengers on vutuv in line with my sources
  So that the smallest writing step runs with every safeguard before structured sections follow

  Scenario: A plan without apply writes nothing
    Given a vutuv stub whose headline, link and network account differ from the sources
    When the profile is planned without apply
    Then the plan lists one PATCH of the headline, one POST of the link and one PATCH of the network account
    And every request to the stub is a GET

  Scenario: Apply writes exactly the plan and a second run changes nothing
    Given the same differing vutuv stub
    When the profile is planned with apply
    Then exactly the planned requests are sent, each with only its allowed fields
    And the network account is written as provider and handle
    And a second run with unchanged data sends no request

  Scenario: A messenger is written as provider and its canonical contact
    Given a profile without a messenger, and a source Threema address in lower case
    When the profile is planned with apply, and again
    Then the messenger is created with provider and the contact in vutuv's stored form
    And after vutuv's normalisation the next run sends nothing
    And a Threema address that is no 8-character id stops the run

  Scenario: The provider alone is no identity
    Given a Threema contact and a LinkedIn account in the sources, vutuv holding other values of the same providers
    When the profile is planned with apply
    Then neither is overwritten; both are candidates to clarify, and the run is not a success
    And a confirmed assignment patches exactly that entry
    And the exact entry next to a second one of the same provider leaves the second alone

  Scenario: Entries only on vutuv and entries to clarify get no request
    Given a link and a network account only on vutuv, and a link that is only a candidate
    When the profile is planned with apply
    Then neither gets a request, the candidate is listed to clarify, and the run is not a success

  Scenario: A confirmed assignment turns a candidate into a change of exactly that entry
    Given a link vutuv holds over http and the source names its vutuv id
    When the profile is planned with apply
    Then exactly that entry is patched with the new address
    And the plan says that vutuv drops the verification of a verified entry
    And an assignment to an id vutuv does not have stops the run

  Scenario: The privacy gate checks the whole plan before the first write
    Given a source link whose description carries a synthetic private e-mail address
    When the profile is planned with apply
    Then the run fails naming the category, not the value, sends no request, and leaves no plan

  Scenario: A plan outside the allowlist or the limits stops before the first write
    Given a request with a field the allowlist does not name, and a description longer than vutuv accepts
    When the plan is validated
    Then both stop the run naming request and field
    And every field the allowlist names has a limit, so no field reaches vutuv unchecked

  Scenario: A refused write stops the run and plans the rest again
    Given a vutuv stub that refuses the second write
    When the profile is planned with apply
    Then the run fails naming status and fields, sends nothing after it, and repeats nothing
    And the plan is computed again from a fresh read and lists the requests still open

  Scenario: An uncertain POST is not repeated
    Given a vutuv stub that creates the link but loses the answer
    When the profile is planned with apply
    Then the run fails as uncertain and sends no second POST
    And the fresh read shows the link as created, so the remaining plan holds no POST for it
    And when the fresh read fails, the run stops without a new plan

  Scenario: The privacy gate reads the values as they are sent
    Given a valid headline change and a source link whose description holds a synthetic private address split by a tab
    When the profile is planned with apply
    Then the gate finds it although the rendered JSON escapes the tab, and nothing is sent

  Scenario: An unexpected failure of a write is uncertain and plans the rest again
    Given a vutuv stub whose second write fails with an error that is no write error
    When the profile is planned with apply
    Then the run stops as uncertain, repeats nothing, and the plan is computed again

  Scenario: The write client classifies answers it does not expect
    Given a local server that answers a write with a list, with unknown error fields, or with a server error
    When a link is posted
    Then a 4xx is a refusal naming only fields the request carried, a 5xx is uncertain, and no value or token is printed

  Scenario: A write that leaves an entry to clarify is no success
    Given a vutuv stub where a second, identical contact link appears while the run writes
    When the profile is planned with apply
    Then the safe writes are sent, the run is not reported as reconciled, and what is open stays visible

  Scenario: A source value vutuv would refuse stops before the first write
    Given a valid headline change and a source link that is no absolute http(s) address
    When the profile is planned with apply
    Then the run fails naming the attribute and sends nothing
    And a POST without a field its endpoint needs stops the run as well

  Scenario: Only apply asks for the write token
    Given an environment with only a write token, and one with only a read token
    When the profile is planned without apply, and with apply
    Then the plan does not take the write token, and apply does not take the read token
    And the token the run does not use is dropped before anything else sees the environment

  Scenario: A source address that is no network handle stops the run
    Given a LinkedIn address with a deeper path
    When the sources are read
    Then the run fails naming the attribute
    And a trailing slash or another host case is the same handle

  Scenario: Apply confirms no manual field
    Given the confirmations of the manual targets
    When the profile is planned with apply
    Then the confirmations are unchanged
