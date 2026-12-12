Feature: Laws of the rules on generated C files
  Each scenario generates small C files with the `prop` package (specs/props.agc), runs cchecker on each and checks a
  law. A case that breaks it is shrunk, and the failure shows the seed and the C file. Every batch of an outline
  derives its own seed from CCHECKER_PROP_SEED (or from a drawn seed, when the run does not set it), so the batches
  do not re-run one another's cases; the seed a failure shows is the derived one, and giving it back as
  CCHECKER_PROP_SEED with that batch selected runs the same cases again. The fast tier runs a few cases; the
  scenarios tagged @slow run many, in rows that each stay within the 30 s of a scenario.

  Scenario: Every batch gets its own seed, and the seed printed for a batch replays that batch
    Then the seeds derived for batches 1 to 12 from 4242 are distinct and replay by their printed seed

  Scenario: A blocking function stored in a table is always found through it
    Then cchecker finds the blocking function of 15 generated tables

  Scenario: A function stored in a table that does not block is never blamed
    Then cchecker finds nothing in 10 generated tables of a function that does not block

  @slow
  Scenario Outline: A blocking function stored in a table is always found through it, on many cases (<batch>)
    Then cchecker finds the blocking function of 100 generated tables, batch <batch>

    Examples:
      | batch |
      | 1     |
      | 2     |
      | 3     |
      | 4     |
      | 5     |

  @slow
  Scenario Outline: A function stored in a table that does not block is never blamed, on many cases (<batch>)
    Then cchecker finds nothing in 100 generated tables of a function that does not block, batch <batch>

    Examples:
      | batch |
      | 1     |
      | 2     |

  Scenario: The lock walk finds every path that leaves the lock held or releases it unheld, and only those
    Then the lock walk agrees with the oracle on 15 generated functions

  @slow
  Scenario Outline: The lock walk agrees with the oracle on many functions (<batch>)
    Then the lock walk agrees with the oracle on 40 generated functions, batch <batch>

    Examples:
      | batch |
      | 1     |
      | 2     |
      | 3     |
      | 4     |
      | 5     |
      | 6     |
      | 7     |
      | 8     |
      | 9     |
      | 10    |
      | 11    |
      | 12    |

  Scenario: Suppressions hold where the rule says: a trailing comment for its line, one alone for the next line too
    Then suppressions agree with the rule on 15 generated files

  Scenario: With nothing to suppress, every suppression is unused
    Then every suppression is unused in 10 generated files with nothing to suppress

  @slow
  Scenario Outline: Suppressions agree with the rule on many files (<batch>)
    Then suppressions agree with the rule on 100 generated files, batch <batch>

    Examples:
      | batch |
      | 1     |
      | 2     |
      | 3     |
      | 4     |
      | 5     |

  @slow
  Scenario Outline: With nothing to suppress, every suppression is unused, on many files (<batch>)
    Then every suppression is unused in 100 generated files with nothing to suppress, batch <batch>

    Examples:
      | batch |
      | 1     |
      | 2     |
