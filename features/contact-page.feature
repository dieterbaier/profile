# Living documentation for the public contact page and its QR code.
#
# Bridged to: test/contact_page_test.rb (classic Minitest, no native BDD runner
# in this repository). Each scenario maps to a test method named after the
# sanitized scenario title, with Given/When/Then comment anchors inside it.
#
# https://dieterbaier.eu/contact is a stable entry point for e-mail signatures,
# slides and conversations, independent of the CV. Issue #173.

Feature: Public contact page with a stable address and a QR code
  As a visitor of the website
  I want every released contact channel on one page at a stable address
  So that I can reach the owner without going through the CV

  Scenario: The contact page lists every released channel by name
    Given the contact page as it renders in German and in English
    When its links are read
    Then LinkedIn, Fediverse, Threema, GitHub, GitLab and Sessionize are each linked and named in text

  Scenario: The contact page carries no unreleased contact data
    Given the contact page as it renders in German and in English
    When it is searched for contact data
    Then it has no e-mail link, no phone link and no contact card, no e-mail address or phone number in its text, and its source uses no private contact attribute
    And a page with a synthetic e-mail address or phone number in its text, or with another channel in its list, is refused

  Scenario: Public contact links are maintained in one place
    Given the profile sources outside generated output
    When they are searched for each public contact address
    Then each address is written exactly once, in profileLinks.adoc

  Scenario: The navigation leads to the contact page in every language
    Given the navigation, the interface terms and the page sources
    When the contact entry is read
    Then every page links the contact page of its language and the contact page marks itself active

  Scenario: The QR code encodes the stable address and nothing else
    Given a QR code generated the way the build generates it
    When it is decoded
    Then it holds exactly the stable contact address, and a code holding anything else is refused

  Scenario: The built site is checked for the contact page
    Given a rendered site with a contact page in each language
    When a channel, the navigation link of a language or the QR code is wrong, or an e-mail link is added
    Then the check names each problem, and the site build runs the check

  Scenario: The stable address redirects to the page
    Given the server configuration and the deployment workflow
    When the redirect and the deploy job are read
    Then /contact redirects to the page in each language, a job after the site deploy requests the address, and only the contact page on the origin of the address passes
