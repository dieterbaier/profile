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
      | source             |
      | build/site-private |
      | build/site-preview |
      | build              |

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

  Scenario Outline: A transfer written in another form is read like any other
    Given a deploy job whose transfer of build/site-private to the public site uses <form>
    When its workflow is checked
    Then the check fails naming the job and build/site-private

    Examples:
      | form                        |
      | bundled options             |
      | a command after a semicolon |
      | a continued line            |

  Scenario Outline: A deploy job the check cannot read is refused
    Given a deploy job that transfers with <form>
    When its workflow is checked
    Then the check fails naming the job and what it cannot read

    Examples:
      | form                      |
      | lftp -e                   |
      | lftp -f                   |
      | a piped script            |
      | an lftp source            |
      | an lftp put               |
      | a target directory option |
      | rsync                     |
      | scp                       |

  Scenario Outline: A deploy job that runs a program outside its list is refused
    Given a job with webspace credentials that runs <code>
    When its workflow is checked
    Then the check fails naming the job and the command

    # A deploying job runs only the programs the real deploy jobs use: lftp,
    # apt-get, git, cp, mkdir, cd, echo, and ruby as the guard. A list of
    # forbidden programs would always miss the next wrapper.
    Examples:
      | code                          |
      | a script file                 |
      | a shell reading a file        |
      | an interpreter with a file    |
      | inline interpreter code       |
      | a sourced file                |
      | make                          |
      | npm run                       |
      | gradle                        |
      | a shell behind timeout        |
      | a shell behind env            |
      | a shell behind sudo -E        |

  Scenario: An action in a job with webspace credentials is refused
    Given a job with webspace credentials that deploys through an action
    When its workflow is checked
    Then the check fails naming the job and the action

  Scenario: A public transfer that is only a dry run fails
    Given a deploy job whose only mirror of build/site to the public site is a dry run
    When its workflow is checked
    Then the check fails naming the job and the dry run
    And it reports that nothing publishes build/site

  Scenario Outline: A public transfer that publishes only part of the site fails
    Given a deploy job whose only mirror of build/site to the public site has <form>
    When its workflow is checked
    Then the check fails naming the job and <form>
    And it reports that nothing publishes build/site

    # The public transfer carries no option but -R, --delete, --verbose, and
    # --parallel. A transfer to another destination may use every option the
    # check reads, exclusions included.
    Examples:
      | form                        |
      | no recursion                |
      | only existing files         |
      | only missing files          |
      | a time range                |
      | an include filter           |
      | an exclusion of every name  |
      | an exclusion by expression  |
      | ignoring the time           |
      | a bye before the mirror     |

  Scenario: A public transfer that may fail quietly fails
    Given a deploy job whose transfer of build/site has continue-on-error
    When its workflow is checked
    Then the check fails naming the job and continue-on-error

  Scenario: A second lftp call after a bye is read on its own
    Given a deploy job whose step lists the webspace with one lftp call and then mirrors build/architecture with another
    When its workflow is checked
    Then no problem is reported

  Scenario: A workflow set without a readable public transfer fails
    Given workflows whose only deploy job transfers the architecture
    When they are checked
    Then the check fails, because nothing publishes build/site in a form it reads

  Scenario Outline: A step between the guard and the transfer fails
    Given a deploy job with <step> between its guard and the transfer of build/site
    When its workflow is checked
    Then the check fails naming the job and build/site

    Examples:
      | step                                   |
      | an artifact downloaded into build/site |
      | a link that replaces build/site        |
      | the installation of lftp               |

  Scenario: Options with values and a trailing slash are read correctly
    Given a deploy job that mirrors build/site with -P5 and --parallel=2 to the public site with a trailing slash
    And mirrors build/architecture with --exclude-glob .git and -x a value
    When its workflow is checked
    Then no problem is reported

  Scenario Outline: A glob or link that reaches a non-public target fails
    Given a deploy job that reaches <target> through <form> before checking and mirroring build/site
    When its workflow is checked
    Then the check fails naming the job and <target>

    Examples:
      | form                     | target             |
      | a glob                   | build/site-preview |
      | a link made inside build | build/site-private |

  Scenario Outline: An environment that could change the guard fails
    Given a deploy job with <form>
    When its workflow is checked
    Then the check fails naming the job and the setting

    Examples:
      | form                      |
      | RUBYOPT on the guard step |
      | PATH for the job          |
      | a write to GITHUB_ENV     |

  Scenario Outline: An lftp call with a prefix is read as lftp
    Given a deploy job that starts lftp with <prefix> and mirrors build/architecture to the public site
    When its workflow is checked
    Then the check fails naming the job and build/architecture

    Examples:
      | prefix                |
      | a variable assignment |
      | sudo                  |

  Scenario: lftp fed by a here-string is refused
    Given a deploy job that feeds lftp its commands from a here-string
    When its workflow is checked
    Then the check fails naming the job and the lftp call

  Scenario: A workflow with YAML anchors is read
    Given a workflow whose deploy job takes its environment from a YAML anchor
    When its workflow is checked
    Then no problem is reported

  Scenario: A workflow that is not valid YAML is refused
    Given a workflow file that is not valid YAML
    When its workflow is checked
    Then the check fails naming the file, without a stack trace

  Scenario Outline: A transfer that runs after a failed guard fails
    Given a deploy job whose transfer of build/site runs under <condition>
    When its workflow is checked
    Then the check fails naming the job, build/site, and the condition

    # `success()` is what GitHub Actions applies anyway; it is refused too, so
    # the rule stays "no if" rather than a judgement on each expression.
    Examples:
      | condition                |
      | always()                 |
      | failure()                |
      | ${{ !cancelled() }}      |
      | success() \|\| failure() |
      | success()                |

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

  Scenario Outline: A transfer step that runs more than lftp fails
    Given a deploy job whose transfer step of build/site also runs <command>
    When its workflow is checked
    Then the check fails naming the job, build/site, and the command

    # A name built at run time is not resolved by reading the text, so the
    # rule is the form of the step, not what the command touches.
    Examples:
      | command                              |
      | a copy into build/site               |
      | a copy from a name built at run time |
      | a command after the lftp call        |

  Scenario Outline: An lftp call that could run more than its transfer fails
    Given a deploy job whose lftp call of build/site contains <form>
    When its workflow is checked
    Then the check fails naming the job and the line

    # The shell expands the heredoc and the lftp line before lftp reads them,
    # so only the webspace variables may be expanded there.
    Examples:
      | form                                       |
      | a setting that runs a command at exit      |
      | a command substitution in the heredoc      |
      | a GitHub expression in the heredoc         |
      | a variable other than SFTP_ in the heredoc |
      | a substitution behind a comment sign       |
      | a command substitution in the lftp line    |

  Scenario Outline: A shell that could skip the guard or the transfer fails
    Given a deploy job that checks and mirrors build/site under <shell>
    When its workflow is checked
    Then the check fails naming the job and the shell

    Examples:
      | shell                                   |
      | a default shell for the workflow        |
      | a default shell for the job             |
      | a shell of its own on the transfer step |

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
