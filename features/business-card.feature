# Living documentation for the local business card generated from CardDAV.
#
# Bridged to: test/business_card_test.rb (classic Minitest, no native BDD runner
# in this repository). Each scenario maps to a test method named after the
# sanitized scenario title, with Given/When/Then comment anchors inside it.
#
# Every contact here is synthetic. Whether the card imports on the target
# device is checked by hand with a locally generated card. Issue #172.

Feature: Local business card from the own CardDAV contact card
  As the owner of the profile
  I want a compact vCard and a QR code holding it, made from my own contact card
  So that I can pass my contact on deliberately, offline, without maintaining it twice

  Scenario: Only the allowlisted properties are taken over
    Given a contact card with name, organisation, several e-mail addresses and phone numbers, an address, a photo, a birthday and a note
    When it is reduced with an allowlist of name, organisation, the work e-mail and the mobile number
    Then the card holds exactly those, in the order of the allowlist

  Scenario: Private properties are never taken over
    Given the allowlist of a card not marked private that names a birthday, a birthplace, a photo, a note, a private address, a private e-mail address or a private phone number
    When the configuration is read
    Then it is refused, naming the property, and a home value matched by a rule without type is left out

  Scenario: An address typed home and work is a private address
    Given a contact card with an address typed both home and work
    When a rule asks for the work address, or names the type home
    Then the address is not taken over, and the rule naming home is refused

  Scenario: Quoted parameters are written back as they were
    Given a selected property with a quoted parameter that holds a colon, a semicolon and a comma
    When the card is reduced
    Then the line is written back unchanged and parses to the same value

  Scenario: Only a private card carries the private e-mail address and phone number
    Given a card marked private with rules naming the type home, and one rule without type
    When the card is reduced
    Then it carries the home values its rules name, the rule without type picks no home value, and a private address stays refused

  Scenario: Several cards are written from one contact card
    Given a configuration with a business card and a private card, and outputs of an earlier run
    When the cards are generated
    Then each card has its own vCard and QR code, earlier outputs are gone, and a failing card names itself and leaves no output behind

  Scenario: An index counts from one
    Given an allowlist rule with an index of zero, a negative number or text
    When the configuration is read
    Then it is refused, naming the field

  Scenario: A card without a name is refused
    Given an allowlist without FN or N
    When the card is reduced
    Then it fails, naming the missing property

  Scenario: The QR code decodes to the generated vCard
    Given a compact card
    When the vCard and the QR code are written
    Then both are in the output directory and the QR code decodes to exactly the vCard

  Scenario: A card too large for a QR code is refused
    Given a card larger than a QR code can hold
    When the QR code is written
    Then it fails with a message saying to select fewer fields, and no output is left behind

  Scenario: The card is read from CardDAV by resource or by UID, read-only
    Given a CardDAV server reached through a recording transport
    When the card is read by its resource path and by its UID
    Then only GET and REPORT are sent, the UID search returns exactly one card, and plain HTTP is refused

  Scenario: The app password is looked up by service and account
    Given a password source naming a keychain service and an account
    When the keychain lookup is built
    Then it asks security for exactly that service and account and prints only the password

  Scenario: Errors name no credentials and no contact values
    Given a server that refuses the credentials, and a search that finds two cards
    When the card is read
    Then the message says what failed without the user name, the password or a contact value

  Scenario: A UID search accepts only the card with the configured UID
    Given a server that answers a UID search with a single card of another UID
    When the card is read
    Then it is refused without naming either UID

  Scenario: A failed run leaves no card behind
    Given outputs of an earlier run
    When a run fails while reading the contact card, selecting the fields or writing a QR code
    Then no business card file is left in the output directory, and other files there are kept

  Scenario: The business card stays local
    Given the build, the workflows and the configuration template
    When they are read
    Then no other task depends on generateBusinessCard, no workflow runs it, its output is no uploaded path, and the template holds placeholders only
