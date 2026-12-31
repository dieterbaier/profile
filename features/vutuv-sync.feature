# Living documentation for writing the headline, the links, the network
# accounts, the messengers, the stations, the tags and the publications of the vutuv.de profile
# from the public profile sources.
#
# Bridged to: test/vutuv_sync_test.rb (classic Minitest, no native BDD runner
# in this repository). Each scenario maps to a test method named after the
# sanitized scenario title, with Given/When/Then comment anchors inside it.
# Traceability is a reviewer-verifiable convention, not a build-enforced link.
#
# The profile sources are leading; vutuv is a one-way projection of them,
# triggered by hand (ADR-014). Every run reads fresh and plans from that read;
# only -Papply writes. Issues #184, #185, #186, #187 and #192, parent #181, quality scenarios QS-007 and
# QS-008. The tests run against a stub, never against vutuv.

Feature: The vutuv headline, links, network accounts, messengers, stations, tags and publications follow the profile sources
  As the owner of the profile
  I want to bring the headline, the links, the network accounts, the messengers and the stations on vutuv in line with my sources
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
    Given a request with a field the allowlist does not name, a value longer than vutuv accepts, and a tag name vutuv would store otherwise or refuse
    When the plan is validated
    Then both stop the run naming request and field
    And every field the allowlist names has a rule, so no field reaches vutuv unchecked

  Scenario: A refused write stops the run and plans the rest again
    Given a vutuv stub that refuses the second write
    When the profile is planned with apply
    Then the run fails naming status and fields, sends nothing after it, and repeats nothing
    And the plan is computed again from a fresh read and lists the requests still open

  Scenario: Apply writes the report afresh with the ids of the new entries
    Given a report of an earlier run and a profile that differs from the sources
    When the profile is planned without apply, then with apply
    Then the plan leaves the report alone, the apply writes it afresh
    And it names the entry just created by its vutuv id, as matching the source

  Scenario: An apply that stops before reading leaves no old report
    Given a report of an earlier run and a configuration that is missing
    When the profile is planned with apply, and without
    Then the apply stops on the configuration and has removed the report, a plan leaves it alone

  Scenario: A message that would show a private value names only its category
    Given a report of an earlier run, and an assignment of a synthetic link that names a private address and no vutuv entry
    When the profile is planned with apply
    Then the run fails naming the category, not the value, writes nothing and leaves no report
    And with a privacy configuration of only some categories, the message is not shown, only the diagnosis of the gate

  Scenario: A failed apply still writes the report
    Given a report of an earlier run and a vutuv stub that refuses the second write
    When the profile is planned with apply
    Then the run fails as before and says the report was written afresh from the profile as the run left it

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

  Scenario: An assigned station is patched onto the sources even with another organization and start year
    Given an imported station with another organization, start year, month and no description, assigned by vutuv_id
    When the profile is planned with apply, and again
    Then exactly that entry is patched with the differing fields, its month removed, nothing created
    And no follower is told and no kind is sent
    And the next run sends nothing

  Scenario: A plausible unassigned station is clarified not created
    Given a source station that only resembles an imported one (one name inside the other, no assignment)
    When the profile is planned with apply
    Then no POST and no PATCH of the station, and the run is not a success

  Scenario: A new station is created with years and description only
    Given a source station vutuv does not have
    When the profile is planned with apply, and again
    Then it is created with role, organization, description and years, no month, kind or announcement

  Scenario: A station without a description is written with none
    Given a source station without a description, new on vutuv, and an assigned one vutuv holds with null
    When both are planned with apply, and again
    Then the new one is created with description null, and the next run sends nothing
    And the assigned one only loses its month; null is no difference to no description

  Scenario: The description of a station passes the privacy gate
    Given an assigned station whose description carries a synthetic private phone number, its blocks split by a space, a tab or a narrow no-break space
    When the profile is planned with apply
    Then the run fails naming the category, sends nothing and leaves no plan

  Scenario: An unassigned station is only the entry that already is it
    Given unassigned source stations and imported entries that share only organization and start year, only role and organization, or are two
    When the profile is planned with apply
    Then no station is patched or created, the entry is to clarify, and the run is not a success
    And an entry that already is the source station in every field is a match, so a second run sends nothing

  Scenario: A station that ends before it starts stops before the first write
    Given a plan whose headline write is valid, with a new station that ends before it starts, or an assigned one a new start year would make end before it starts
    When the profile is planned with apply
    Then the run stops before the first write, the valid headline included

  Scenario: A release is confirmed again right before its delete
    Given a released station, and a profile edited while the other writes run, so the entry has another title by then
    When the profile is planned with apply
    Then the planned writes before it are sent, the DELETE is not
    And the plan left shows the release to clarify

  Scenario: Only released stations confirmed by a fresh read are deleted
    Given three imported stations without a counterpart, two of them released, one released one changed since
    When the profile is planned with apply
    Then exactly the released entry that still has its released title and organization is deleted, last
    And the one changed since is to clarify, the unreleased one stays, the vanished one needs nothing
    And without a release nothing is deleted
    And a release of an entry a station is assigned to stops the run before anything is sent

  Scenario: A station value vutuv would refuse stops before the first write
    Given station requests with a year before 1920, a month that is not removed, a description over 10 000 characters, and a kind
    When the plan is validated
    Then the run stops naming request and field

  Scenario: The write client sends a DELETE without a body
    Given a local server that answers a DELETE with 204 and records the request
    When a released station is deleted
    Then the request is a DELETE of exactly that path, with no body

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

  Scenario: A selected skill is created as a tag and a second run changes nothing
    Given selected skills vutuv does not have, one of them a name vutuv links to a global tag of its own spelling
    When the profile is planned with apply, and again
    Then each is created by its name alone
    And the tag vutuv shows as "rest api" is the same tag, so the next run sends nothing

  Scenario: A tag with endorsements stays untouched while its source is unchanged
    Given a tag with endorsements that matches its skill, and one only on vutuv with endorsements and no release
    When the profile is planned with apply
    Then neither is deleted, renamed or created again

  Scenario: A tag that only resembles a skill is clarified not created
    Given a skill whose name vutuv holds only with the separators left out
    When the profile is planned with apply
    Then nothing is created or deleted, and the tag is to clarify

  Scenario: A tag vutuv links by its slug is the selected skill
    Given a selected skill named as the slug of an endorsed tag vutuv shows by another name
    When the profile is planned with apply
    Then it is the same tag, nothing is created or deleted
    And a release of that tag stops the run before anything is sent

  Scenario: A skill matching one tag by name and another by slug is ambiguous
    Given a selected skill whose key is the name of one tag and the slug of another
    When the profile is planned with apply
    Then nothing is created or deleted, and the skill is to clarify

  Scenario: Only released tags are deleted before new ones are created
    Given a full profile of 15 tags, 14 of them released with name and endorsements
    When the profile is planned with apply
    Then the 14 released tags are deleted, each before the new tag is created
    And the plan named each deletion by id, name and endorsements
    And a release of a tag a skill is matched with stops the run before anything is sent

  Scenario: Two releases of one entry stop the run whatever their order
    Given a released tag, released a second time with an endorsement it does not have, and a released station released twice
    When the profile is planned with apply
    Then the run stops naming the list and positions, and nothing is sent

  Scenario: A tag release to clarify stops the run before the first write
    Given released tags, one endorsed since its release and one an honor tag, and a new selected skill
    When the profile is planned with apply
    Then nothing is sent, not even a request of another section
    And the plan shows both releases to clarify and that apply sends nothing

  Scenario: A tag name vutuv refuses stops the run before a released tag is deleted
    Given a released tag and a selected skill named as a web address
    When the profile is planned with apply
    Then the run stops naming the field, and nothing is deleted or created

  Scenario: A plan with more tags than vutuv allows stops before the first write
    Given a full profile of 15 tags without a release and a new selected skill
    When the profile is planned with apply
    Then the run stops naming the limit, and nothing is sent

  Scenario: A tag release is confirmed again right before its delete
    Given a released tag that is endorsed while the writes before it run
    When the profile is planned with apply
    Then the tag is not deleted, no tag is created, and the run stops naming it

  Scenario: A missing skill source deletes no tag
    Given released tags, and a skills matrix that yields no tag
    When the profile is planned with apply
    Then the run stops before anything is sent

  Scenario: A selected publication is created and a second run changes nothing
    Given a publication of the CV selection vutuv does not have
    When the profile is planned with apply, and again
    Then it is created with title, address, publisher, year, month and description, and no follower is told
    And the next run sends nothing

  Scenario: An assigned publication with a changed address and title is patched
    Given a publication assigned by vutuv_id whose address and title changed in the sources
    When the profile is planned with apply
    Then exactly that entry is patched with the fields that differ, and nothing is created

  Scenario: A changed address without an assignment is clarified not created
    Given a publication whose address changed in the sources, without an assignment, under its title on vutuv
    When the profile is planned with apply
    Then nothing is created or patched, and the entry is to clarify

  Scenario: A publication several entries could be is not written
    Given two vutuv entries under the address of one source publication
    When the profile is planned with apply
    Then neither is patched, nothing is created, and the entry is ambiguous

  Scenario: An entry assigned to a publication that left the selection is not taken over
    Given the entry p1 still assigned to a source the CV no longer selects, and a new publication under its address
    When the profile is planned with apply
    Then p1 is neither patched nor is a second entry created, and the new publication is to clarify

  Scenario: A publication that left the CV selection stays on vutuv
    Given a vutuv entry of a publication the CV no longer selects
    When the profile is planned with apply
    Then it is neither deleted nor changed, and the plan names it as only on vutuv
