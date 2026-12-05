# Living documentation for keeping non-public targets away from the public
# deployment. Issue #95, ADR-012.
#
# Bridged to: test/deploy_sources_test.rb (classic Minitest). Each scenario maps
# to a test method named after the sanitized scenario title, with Given/When/Then
# comment anchors inside it. A Scenario Outline maps to one method that runs
# every example.

Feature: Deploy sources
  As the owner of the profile publishing system
  I want the pipeline to refuse publishing a non-public target to the public site
  So that a workflow edit cannot put drafts on dieterbaier.eu

  Scenario: The public deployment publishes the public target
    Given the workflows of this repository
    When their deploy jobs are checked
    Then no problem is reported

  Scenario Outline: A public deployment pointed at another target fails
    Given a deploy job that mirrors <source> to the public site
    When its workflow is checked
    Then the check fails naming the job and <source>

    Examples:
      | source              |
      | build/site-private  |
      | build/site-preview  |
      | build               |

  Scenario: A transfer to an unregistered destination fails
    Given a deploy job that mirrors build/site-preview to a destination nobody registered
    When its workflow is checked
    Then the check fails naming the job and the destination

  Scenario: A non-public target copied into the public target fails
    Given a deploy job that copies build/site-preview into build/site before mirroring build/site
    When its workflow is checked
    Then the check fails naming the job and build/site-preview

  Scenario: The public deployment checks its source before the transfer
    Given a deploy job that mirrors build/site to the public site without checking it first
    When its workflow is checked
    Then the check fails naming the job and build/site

  Scenario: A check of another directory does not count
    Given a deploy job that checks build/architecture and then mirrors build/site to the public site
    When its workflow is checked
    Then the check fails naming the job and build/site

  Scenario Outline: A guard that may not stop the transfer does not count
    Given a deploy job whose check of build/site has <guard>
    When its workflow is checked
    Then the check fails naming the job and build/site

    Examples:
      | guard                     |
      | a condition               |
      | continue-on-error         |
      | its own working directory |
      | another shell             |
      | an ignored exit status    |

  Scenario Outline: A transfer that runs after a failed guard fails
    Given a deploy job whose transfer of build/site runs under <condition>
    When its workflow is checked
    Then the check fails naming the job, build/site, and the condition

    # `success()` is what GitHub Actions applies anyway; it is refused too, so
    # the rule stays "no if" rather than a judgement on each expression.
    Examples:
      | condition              |
      | always()               |
      | failure()              |
      | ${{ !cancelled() }}    |
      | success() \|\| failure() |
      | success()              |

  Scenario Outline: A transfer that resolves its source elsewhere fails
    Given a deploy job that checks and mirrors build/site with <change>
    When its workflow is checked
    Then the check fails naming the job and the directory change

    Examples:
      | change                                   |
      | a working directory for the workflow     |
      | a working directory for the job          |
      | a working directory on the transfer step |
      | a cd before the transfer                 |
      | an lftp lcd before the transfer          |

  Scenario: A registered preview destination takes its own target only
    Given a registry that adds the preview destination for build/site-preview
    When a job that mirrors build/site-preview to it is checked
    Then no problem is reported
    And a job that mirrors build/site-preview to the public site still fails

  Scenario Outline: A target with pages of a non-public target is refused
    Given a target whose page carries <mark>
    When the target is checked before the transfer
    Then the check fails naming the page and <mark>

    Examples:
      | mark          |
      | noindex       |
      | status notice |

  Scenario: The public target passes the check before the transfer
    Given a target whose pages carry neither noindex nor a status notice
    When the target is checked before the transfer
    Then no problem is reported

  Scenario: A missing target is refused
    Given a deploy job whose target directory does not exist
    When the target is checked before the transfer
    Then the check fails naming the directory

  Scenario: A target without pages is refused
    Given a target that holds assets but no page
    When the target is checked before the transfer
    Then the check fails naming the directory, because mirroring it would empty the public site

  Scenario: The check runs on every pipeline change
    Given the workflows of this repository
    When the pull request check and the build job are read
    Then both run the deploy source check, so it fails before any deploy job starts
