# Living documentation for the professional network profiles in the contact block.
#
# Bridged to: test/network_profiles_test.rb (classic Minitest, no native BDD
# runner in this repository). Each scenario maps to a test method named after
# the sanitized scenario title, with Given/When/Then comment anchors inside it.
# Traceability is a reviewer-verifiable convention, not a build-enforced link.
#
# The "Netzwerk" row of the contact block is shared by the website CV, both CV
# PDFs and the GitHub profile README. The Sessionize speaker profile stands next
# to LinkedIn and GitHub in every one of them. Issue #162. The fediverse profile
# stands next to LinkedIn on equal terms. Issue #170; it moved from Mastodon on
# hessen.social to vutuv.de and is named after the network since issue #180.
# rel="me" offers the server a verification link; the tests check the HTML,
# not whether the server recognises it, which is checked on the platform.

Feature: Sessionize is a network profile like LinkedIn
  As the owner of the profile
  I want the Sessionize speaker profile wherever LinkedIn is linked
  So that talks and conference activity are reachable from every profile output

  Scenario: Every contact variant that links LinkedIn also links Sessionize
    Given the contact block as the website CV, both CV PDFs and the README render it
    When each variant is rendered
    Then each variant that links LinkedIn also links the Sessionize profile

  Scenario: The Sessionize URL is maintained in one place
    Given the profile sources outside generated output
    When they are searched for the Sessionize address
    Then it is written exactly once

  Scenario: The Sessionize link in HTML has an accessible name
    Given the contact block as the website CV renders it
    When the Sessionize link is read
    Then it is a link with an address and its image names the speaker profile

  Scenario: In the PDF every network icon is named in text
    Given the contact block as both CV PDFs render it
    When the network row is read
    Then LinkedIn, Fediverse, GitHub, Sessionize and GitLab each appear as a named link

  Scenario: In the PDF every network icon stays on the line of its name
    Given the contact block as both CV PDFs render it
    When the network row wraps
    Then no network icon is separated from its name by a breakable space

  Scenario: Every contact variant that links LinkedIn also links the fediverse profile
    Given the contact block as the website CV, both CV PDFs and the README render it
    When each variant is rendered
    Then each variant that links LinkedIn also links the fediverse profile

  Scenario: The fediverse URL is maintained in one place
    Given the profile sources outside generated output
    When they are searched for the fediverse address
    Then it is written exactly once

  Scenario: The fediverse link in HTML offers a verification link
    Given the contact block as the website CV renders it
    When the fediverse link is read
    Then it carries rel="me" and its image names the fediverse

  Scenario: Every site page's head offers a verification link and credits the author
    Given a German and an English page rendered with the site's header and head
    When the head is read
    Then it links the fediverse profile with rel="me"
    And it names the fediverse account as fediverse:creator
