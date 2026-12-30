# Living documentation for the social network profile texts and their update
# checklist.
#
# Bridged to: test/social_network_profiles_test.rb (classic Minitest, no native
# BDD runner in this repository). Each scenario maps to a test method named after
# the sanitized scenario title, with Given/When/Then comment anchors inside it.
# Traceability is a reviewer-verifiable convention, not a build-enforced link.
#
# The profile repository is the source of the headline and about texts that
# LinkedIn, Sessionize and vutuv carry. Publishing them stays manual; the build renders
# the texts and lists which target fields differ from the last confirmed state.
# Issue #164, quality scenario QS-006. vutuv replaced Mastodon in issue #180.
#
# headline is the profile slogan: the line under the name on the home page.
# about is the professional profile as the website shows it, from "Profil" to
# the end of "Arbeitsweise": short profile, career and way of working. Skills
# matrix, personal commitment, quotes and contact data are not part of it.

Feature: Social network profiles are generated from the profile sources
  As the owner of the profile
  I want the LinkedIn, Sessionize and vutuv texts generated from the public profile sources
  So that the external profiles do not drift apart from the profile and from each other

  Scenario: The headline is the slogan the website shows under the name
    Given the German and the English home page
    When the social network profiles are generated
    Then each language's headline is the slogan under the name on that home page

  Scenario: The about text is the professional profile
    Given the public profile sources in German and English
    When the social network profiles are generated
    Then each language's about text holds the short profile, the career and the way of working as plain text
    And it holds neither the skills matrix nor the personal commitment nor the quotes

  # vutuv holds one headline, one pinned post and one set of biographies, with
  # no language, so the target carries German only. Its editor shows 50 and 150
  # words as guidance; the profile makes them an upper bound that fails the
  # build. Each field is capped at the post body's 20,000 characters.
  Scenario: vutuv carries the German slogan, three biographies and a pinned post
    Given the real target configuration
    When the social network profiles are generated
    Then vutuv carries headline, short, medium and long biography and the pinned post, in German only
    And the short and the medium biography open with the lead sentence and stay within 50 and 150 words
    And the long biography is the about text, and every biography and the post are checked against 20,000 characters
    And the pinned post is the lead sentence, a link to the full profile and hashtags

  Scenario: The pinned post keeps its hashtags as typed
    Given the pinned post sources in German and English
    When the social network profiles are generated
    Then each language's pinned post ends with its hashtags, without AsciiDoc highlighting

  Scenario: A first run without confirmation shows every field as not yet confirmed
    Given no target has ever been confirmed
    When the social network profiles are generated
    Then every field of every target is an open checkbox marked not yet confirmed

  Scenario: Confirming one target leaves the other one open
    Given both targets are open
    When only LinkedIn is confirmed
    Then LinkedIn is shown as unchanged and Sessionize stays open

  Scenario: A changed about text confirmed on one target stays open on the other
    Given both targets were confirmed
    When the German about text changes and the profiles are generated again
    Then the German about field is open on LinkedIn and on Sessionize
    And the other fields and the English version stay confirmed
    When LinkedIn alone is confirmed afterwards
    Then only the German about field on Sessionize stays open

  Scenario: A change to one field leaves every other field confirmed
    Given both targets were confirmed
    When only the English headline source changes and the profiles are generated once
    Then the English headline is open on each target
    And every other field stays confirmed without any new confirmation

  Scenario: Repeated and clean builds produce the same output
    Given the same sources and the same confirmed state
    When the profiles are generated twice, the second time after removing the output
    Then the texts and the checklist are byte-identical

  Scenario: A confirmation names the text that was copied
    Given a generated text that no longer matches its source
    When it is confirmed
    Then the confirmation is refused and nothing is recorded
    And the export is invalidated

  Scenario: A partial confirmation is refused while another text is stale
    Given both targets were confirmed and the texts were generated
    And the German about source changed without generating again
    When only the German LinkedIn headline, which still matches, is confirmed
    Then the confirmation is refused and the confirmed state is unchanged
    And no checklist offers the old about text for copying

  Scenario: After a confirmation the checklist and the texts agree
    Given the texts were generated
    When one field of one target is confirmed
    Then every text and the checklist equal a fresh generation from the same sources and confirmed state

  Scenario: An invalid configuration after a successful build leaves nothing to copy
    Given the profiles were generated successfully
    When the target configuration or the confirmed state is no valid YAML
    Then the error names the file and the export is invalidated

  Scenario: A confirmation with an unknown target keeps the export
    Given the texts were generated
    When a target that is not configured is confirmed
    Then the error names the known targets and the export stays as it was

  Scenario: A text over the field limit is reported, not cut
    Given a target field with a character limit shorter than its text
    When the profiles are generated
    Then the build fails naming target, language and field, and writes no text

  Scenario: A text over its word count is reported, not cut
    Given a target field with a word count shorter than its text
    When the profiles are generated
    Then the build fails naming target, language, field and the word count, and writes no text

  Scenario: An invalid limit after a successful build leaves nothing to copy
    Given the profiles were generated successfully
    When a target field declares a limit that is no positive whole number
    Then the build fails naming target, field and limit, and the export is invalidated

  Scenario: A failure after a successful build leaves nothing to copy
    Given the profiles were generated successfully
    When a later run fails
    Then no text of the earlier run is left and the checklist says not to copy anything

  Scenario: A language without a source is reported, not translated
    Given a target that carries a language the profile has no source for
    When the profiles are generated
    Then the build fails naming the missing language

  Scenario: An unresolved include fails the field
    Given a field source that includes a missing file
    When the profiles are generated
    Then the build fails naming the source

  Scenario: The generated texts are not deployed
    Given the deployment workflows and the site build
    When they are searched for the social network output
    Then none of them reads it
