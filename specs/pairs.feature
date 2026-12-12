Feature: Pairs of calls restored on every path
  CC_PAIR(set, restore) on a function says that in its body, every call of `set` is followed by a call of `restore`
  on every path that returns. On the declaration of `set` itself, it says so in every function that calls `set`. A
  call of `restore` with no `set` before it is a finding in a function that calls `set` on some path, and does nothing
  in one that never calls it. A path that ends in a call that does not return does not need the restore. The body of a
  `set` that carries its own CC_PAIR is how the pair works: it may leave another pair set for its caller, except on a
  return of an error value (a negative constant, a null pointer, a false bool).

  Scenario Outline: A call of a set that a path does not restore is a finding at the function (<case>)
    Given the C file "guard.c" holds:
      """
      #include "stdlib.h"
      #include "cchecker.h"

      void mask_signals(void); void restore_signals(void); void log_restore(void); int work(int n);

      <code>
      """
    When I run cchecker with "--tools rules --json $DIR/guard.c -- -I../include"
    Then the exit code is 1
    And the output includes:
      """
      {"code":"CC-PATH-PAIR-NOT-RESTORED","tool":"rules","file":"$DIR/guard.c","line":6,"column":<column>,
      """

    Examples:
      | case               | column | code                                                                                                                                                                                                                |
      | early return       | 44     | CC_PAIR(mask_signals, restore_signals) int guarded(int n) { mask_signals(); if (work(n)) return -1; restore_signals(); return 0; }                                                                                  |
      | error path         | 44     | CC_PAIR(mask_signals, restore_signals) int guarded(int n) { mask_signals(); if (work(n)) goto fail; restore_signals(); return 0; fail: return -1; }                                                                 |
      | set twice          | 44     | CC_PAIR(mask_signals, restore_signals) int guarded(int n) { mask_signals(); mask_signals(); restore_signals(); return n; }                                                                                          |
      | restore first      | 44     | CC_PAIR(mask_signals, restore_signals) int guarded(int n) { restore_signals(); mask_signals(); return n; }                                                                                                          |
      | set form           | 69     | CC_PAIR(mask_signals, restore_signals) void mask_signals(void); int guarded(int n) { mask_signals(); if (work(n)) return -1; restore_signals(); return 0; }                                                         |
      | marked twice       | 133    | CC_PAIR(mask_signals, restore_signals) void mask_signals(void); CC_PAIR(mask_signals, restore_signals) void mask_signals(void); int guarded(int n) { mask_signals(); mask_signals(); restore_signals(); return n; } |
      | both forms         | 108    | CC_PAIR(mask_signals, restore_signals) void mask_signals(void); CC_PAIR(mask_signals, restore_signals) int guarded(int n) { mask_signals(); mask_signals(); restore_signals(); return n; }                          |
      | two pairs on a set | 79     | CC_PAIR(mask_signals, restore_signals) CC_PAIR(mask_signals, log_restore) int guarded(int n) { mask_signals(); log_restore(); log_restore(); return n; }                                                            |

  Scenario Outline: A set restored on every path passes (<case>)
    Given the C file "guard.c" holds:
      """
      #include "stdlib.h"
      #include "cchecker.h"

      void mask_signals(void); void restore_signals(void); void log_restore(void); int work(int n);

      <code>
      """
    When I run cchecker with "--tools rules --json $DIR/guard.c -- -I../include"
    Then the exit code is 0

    Examples:
      | case                    | code                                                                                                                                                                                                                                       |
      | both paths              | CC_PAIR(mask_signals, restore_signals) int guarded(int n) { mask_signals(); if (work(n)) { restore_signals(); return -1; } restore_signals(); return 0; }                                                                                  |
      | goto out                | CC_PAIR(mask_signals, restore_signals) int guarded(int n) { int rc = 0; mask_signals(); if (work(n)) { rc = -1; goto out; } work(n); out: restore_signals(); return rc; }                                                                  |
      | same condition          | CC_PAIR(mask_signals, restore_signals) int guarded(int n) { if (n) mask_signals(); work(n); if (n) restore_signals(); return 0; }                                                                                                          |
      | cleanup                 | static void restore_at(int *p) { (void)p; restore_signals(); } CC_PAIR(mask_signals, restore_at) int guarded(int n) { mask_signals(); int g __attribute__((cleanup(restore_at))) = 0; return work(n + g); }                                |
      | does not return         | CC_PAIR(mask_signals, restore_signals) int guarded(int n) { mask_signals(); if (work(n)) abort(); restore_signals(); return 0; }                                                                                                           |
      | another function        | CC_PAIR(mask_signals, restore_signals) int guarded(int n); int other(int n) { mask_signals(); return work(n); }                                                                                                                            |
      | set form                | CC_PAIR(mask_signals, restore_signals) void mask_signals(void); int guarded(int n) { mask_signals(); work(n); restore_signals(); return 0; }                                                                                               |
      | set defined             | CC_PAIR(mask_signals, restore_signals) void mask_signals(void); void mask_signals(void) { work(0); } int guarded(int n) { mask_signals(); restore_signals(); return n; }                                                                   |
      | a set that wraps        | CC_PAIR(mask_signals, restore_signals) void mask_signals(void); CC_PAIR(enter_quiet, leave_quiet) void enter_quiet(void); void leave_quiet(void); void enter_quiet(void) { mask_signals(); } void leave_quiet(void) { restore_signals(); } |
      | one restore of two sets | CC_PAIR(mask_signals, restore_signals) void mask_signals(void); CC_PAIR(enter_quiet, restore_signals) void enter_quiet(void); int f(int n) { mask_signals(); enter_quiet(); restore_signals(); return n; }                                 |
      | restore alone           | CC_PAIR(mask_signals, restore_signals) void mask_signals(void); int reset(int n) { restore_signals(); return n; }                                                                                                                          |

  Scenario Outline: A set not restored at a call that may jump out is a finding (<case>)
    Given the C file "guard.c" holds:
      """
      #include "cchecker.h"

      void mask_signals(void); void restore_signals(void); <mark> int check(int n);

      CC_PAIR(mask_signals, restore_signals) int guarded(int n) { <body> }
      """
    When I run cchecker with "--tools rules --json $DIR/guard.c -- -I../include"
    Then the exit code is <exit>
    And the output <found>:
      """
      "CC-PATH-PAIR-NOT-RESTORED"
      """

    Examples:
      | case          | mark        | body                                                         | exit | found            |
      | marked        | CC_MAY_JUMP | mask_signals(); int r = check(n); restore_signals(); return r; | 1    | includes         |
      | jumps         | CC_JUMPS    | mask_signals(); int r = check(n); restore_signals(); return r; | 1    | includes         |
      | not marked    |             | mask_signals(); int r = check(n); restore_signals(); return r; | 0    | does not include |
      | checked first | CC_MAY_JUMP | int r = check(n); mask_signals(); restore_signals(); return r; | 0    | does not include |

  Scenario Outline: A restore with no set before it is a finding in a function that calls the set (<case>)
    Given the C file "guard.c" holds:
      """
      #include "cchecker.h"

      void mask_signals(void); void restore_signals(void); int work(int n);

      <code>
      """
    When I run cchecker with "--tools rules --json $DIR/guard.c -- -I../include"
    Then the exit code is <exit>
    And the output <found>:
      """
      {"code":"CC-PATH-PAIR-NOT-SET","tool":"rules","file":"$DIR/guard.c","line":5,"column":44,
      """

    Examples:
      | case               | code                                                                                                                                                                                                                   | exit | found            |
      | restored twice     | CC_PAIR(mask_signals, restore_signals) int guarded(int n) { mask_signals(); restore_signals(); restore_signals(); return n; }                                                                                          | 1    | includes         |
      | restore first      | CC_PAIR(mask_signals, restore_signals) int guarded(int n) { restore_signals(); mask_signals(); restore_signals(); return n; }                                                                                          | 1    | includes         |
      | restored once      | CC_PAIR(mask_signals, restore_signals) int guarded(int n) { mask_signals(); restore_signals(); return n; }                                                                                                             | 0    | does not include |
      | no set in function | CC_PAIR(mask_signals, restore_signals) int guarded(int n) { restore_signals(); restore_signals(); return n; }                                                                                                          | 0    | does not include |
      | restore skips set  | CC_PAIR(mask_signals, restore_signals) int guarded(int n) { if (n) goto out; mask_signals(); work(n); out: restore_signals(); return n; }                                                                              | 1    | includes         |
      | one restore of two | CC_PAIR(mask_signals, restore_signals) void mask_signals(void); CC_PAIR(enter_quiet, restore_signals) void enter_quiet(void); int f(int x) { if (x) mask_signals(); else enter_quiet(); restore_signals(); return 0; } | 0    | does not include |
      | set past the count | CC_PAIR(mask_signals, restore_signals) int guarded(int n) { mask_signals(); mask_signals(); mask_signals(); work(n); restore_signals(); restore_signals(); restore_signals(); return n; }                              | 0    | does not include |

  Scenario: A set made three times and restored twice is not restored, and three restores restore it
    The count clamps at two, so the third set is clamped: a path that ends with the count at zero and the set
    clamped still owes a restore, and a third restore pays it.

    Given the C file "guard.c" holds:
      """
      #include "cchecker.h"

      void mask_signals(void); void restore_signals(void);

      CC_PAIR(mask_signals, restore_signals) int short_pair(int n) { mask_signals(); mask_signals(); mask_signals(); restore_signals(); restore_signals(); return n; }
      CC_PAIR(mask_signals, restore_signals) int balanced_pair(int n) { mask_signals(); mask_signals(); mask_signals(); restore_signals(); restore_signals(); restore_signals(); return n; }
      """
    When I run cchecker with "--tools rules --json $DIR/guard.c -- -I../include"
    Then the exit code is 1
    And the output includes:
      """
      {"code":"CC-PATH-PAIR-NOT-RESTORED","tool":"rules","file":"$DIR/guard.c","line":5,"column":44,
      """
    And the output does not include:
      """
      "line":6,
      """

  Scenario: A pair over-restored past the floor and set again to balance owes nothing at the exit
    The count floors at minus two, losing a restore; losing one at the floor clears the clamped mark, so the
    path that balances again ends at zero unclamped, while the short twin still owes a restore.

    Given the C file "guard.c" holds:
      """
      #include "cchecker.h"

      void mask_signals(void); void restore_signals(void);

      CC_PAIR(mask_signals, restore_signals) int overrestored(int n) { mask_signals(); mask_signals(); mask_signals(); restore_signals(); restore_signals(); restore_signals(); restore_signals(); restore_signals(); mask_signals(); mask_signals(); return n; }
      CC_PAIR(mask_signals, restore_signals) int short_pair(int n) { mask_signals(); mask_signals(); mask_signals(); restore_signals(); restore_signals(); return n; }
      """
    When I run cchecker with "--tools rules --json $DIR/guard.c -- -I../include"
    Then the exit code is 1
    And the output includes:
      """
      {"code":"CC-PATH-PAIR-NOT-RESTORED","tool":"rules","file":"$DIR/guard.c","line":6,"column":44,
      """
    And the output does not include:
      """
      "line":5,
      """

  Scenario: A pair set four times is restored by four restores, and by three only past the clamp
    Takes past the third are forgotten: four sets count as three, so three restores pay the clamped set and a
    fourth restore counts past zero. Both functions pass by design.

    Given the C file "guard.c" holds:
      """
      #include "cchecker.h"

      void mask_signals(void); void restore_signals(void);

      CC_PAIR(mask_signals, restore_signals) int four_four(int n) { mask_signals(); mask_signals(); mask_signals(); mask_signals(); restore_signals(); restore_signals(); restore_signals(); restore_signals(); return n; }
      CC_PAIR(mask_signals, restore_signals) int four_three(int n) { mask_signals(); mask_signals(); mask_signals(); mask_signals(); restore_signals(); restore_signals(); restore_signals(); return n; }
      """
    When I run cchecker with "--tools rules --json $DIR/guard.c -- -I../include"
    Then the exit code is 0
    And the output does not include:
      """
      "code":"CC-PATH-PAIR-NOT-RESTORED"
      """
    And the output does not include:
      """
      "code":"CC-PATH-PAIR-NOT-SET"
      """

  Scenario: The path of a restore with no set goes from the set to the second restore
    Given the C file "guard.c" holds:
      """
      #include "cchecker.h"

      void gc_pause(void);
      void gc_resume(void);

      CC_PAIR(gc_pause, gc_resume) int guarded(int n) {
        gc_pause();
        gc_resume();
        gc_resume();
        return n;
      }
      """
    When I run cchecker with "--tools rules --json $DIR/guard.c -- -I../include"
    Then the exit code is 1
    And the output includes:
      """
      "message":"guarded calls gc_resume with no call of gc_pause before it on a path"
      """
    And the output includes:
      """
      "path":["7:3 calls gc_pause","8:3 calls gc_resume","9:3 calls gc_resume"]
      """

  Scenario Outline: A set with its own CC_PAIR leaves no other pair set when it returns an error (<case>)
    Given the C file "quiet.c" holds:
      """
      #include "stdlib.h"
      #include "errno.h"
      #include "stdbool.h"
      #include "cchecker.h"

      void mask_signals(void); void restore_signals(void); int work(int n); static int token;
      CC_PAIR(mask_signals, restore_signals) void mask_signals(void);
      typedef void *handle_t; enum status { E_BAD = 1 };
      CC_PAIR(enter_quiet, leave_quiet) <type> enter_quiet(int n);
      void leave_quiet(void) { restore_signals(); }
      <type> enter_quiet(int n) { mask_signals(); if (work(n)) { <failed> } return <ok>; }
      """
    When I run cchecker with "--tools rules --json $DIR/quiet.c -- -I../include"
    Then the exit code is <exit>
    And the output <found>:
      """
      {"code":"CC-PATH-PAIR-NOT-RESTORED","tool":"rules","file":"$DIR/quiet.c","line":11,
      """

    Examples:
      | case                  | type     | failed                        | ok             | exit | found            |
      | a negative constant   | int      | return -1;                    | 0              | 1    | includes         |
      | a null pointer        | void *   | return NULL;                  | (void *)&token | 1    | includes         |
      | a false bool          | _Bool    | return 0;                     | 1              | 1    | includes         |
      | an errno constant     | int      | return -EINVAL;               | 0              | 1    | includes         |
      | a negated enum        | int      | return -E_BAD;                | 0              | 1    | includes         |
      | a cast zero           | void *   | return (void *)0;             | (void *)&token | 1    | includes         |
      | false of stdbool      | bool     | return false;                 | true           | 1    | includes         |
      | a typedef'd pointer   | handle_t | return NULL;                  | (void *)&token | 1    | includes         |
      | a returned variable   | int      | int rc = -1; return rc;       | 0              | 0    | does not include |
      | restored on the error | int      | restore_signals(); return -1; | 0              | 0    | does not include |
      | a positive value      | int      | return 1;                     | 0              | 0    | does not include |
      | a zero int            | int      | return 0;                     | 0              | 0    | does not include |

  Scenario: Two pairs on one set each name their own restore
    Given the C file "guard.c" holds:
      """
      #include "cchecker.h"

      void mask_signals(void); void restore_signals(void); void log_restore(void);
      CC_PAIR(mask_signals, restore_signals) CC_PAIR(mask_signals, log_restore) int guarded(int n) { mask_signals(); log_restore(); return n; }
      """
    When I run cchecker with "--tools rules --json $DIR/guard.c -- -I../include"
    Then the exit code is 1
    And the output includes:
      """
      "message":"guarded calls mask_signals and does not call restore_signals after it on every path"
      """
    And the output does not include:
      """
      does not call log_restore
      """

  Scenario: The path of a finding goes from the set to the return that skips the restore
    Given the C file "guard.c" holds:
      """
      #include "cchecker.h"

      void mask_signals(void);
      void restore_signals(void);

      CC_PAIR(mask_signals, restore_signals) int guarded(int n) {
        mask_signals();
        if (n)
          return -1;
        restore_signals();
        return 0;
      }
      """
    When I run cchecker with "--tools rules --json $DIR/guard.c -- -I../include"
    Then the exit code is 1
    And the output includes:
      """
      "line":6,"column":44,
      """
    And the output includes:
      """
      "path":["7:3 calls mask_signals","8:7 true","9:5 returns"]
      """

  Scenario: A pair on a prototype of a header holds in the files that include it
    Given the C file "pairs.h" holds:
      """
      #include "cchecker.h"

      void mask_signals(void);
      void restore_signals(void);
      CC_PAIR(enter_quiet, leave_quiet) void enter_quiet(void);
      void leave_quiet(void);
      CC_PAIR(mask_signals, restore_signals) int guarded(int n);
      """
    And the C file "user.c" holds:
      """
      #include "pairs.h"

      int guarded(int n) {
        mask_signals();
        return n;
      }

      void tick(void) {
        enter_quiet();
      }

      void tock(void) {
        enter_quiet();
        leave_quiet();
      }
      """
    When I run cchecker with "--tools rules --json $DIR/user.c -- -I../include"
    Then the exit code is 1
    And the output includes:
      """
      {"code":"CC-PATH-PAIR-NOT-RESTORED","tool":"rules","file":"$DIR/user.c","line":3,"column":5,
      """
    And the output includes:
      """
      {"code":"CC-PATH-PAIR-NOT-RESTORED","tool":"rules","file":"$DIR/user.c","line":8,"column":6,
      """
    And the output does not include:
      """
      "line":12
      """
