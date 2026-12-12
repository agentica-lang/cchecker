Feature: Locks on every path
  The rules tool builds a control flow graph of each function that takes or drops a lock, and follows every path: a
  lock the function takes is released on every path that returns, and a lock it releases is one it holds. A lock is the
  expression the call names (`&q->mu` is `q->mu`). A path that ends in a call that does not return holds what it holds;
  a call that may jump out (CC_MAY_JUMP) or always jumps (CC_JUMPS) is a way out where the lock must be released too. A
  function that takes a lock for its caller says so with CC_ACQUIRES, and one that drops it with CC_RELEASES. The
  finding is at the function, and `path` is the path that breaks the rule.

  Scenario Outline: A path that leaves a lock held is a finding at the function (<case>)
    Given the C file "pop.c" holds:
      """
      #include "pthread.h" /* found in the system folders */
      #include "stdlib.h"
      #include "cchecker.h"

      struct queue { pthread_mutex_t mu; pthread_cond_t cv; int n; };
      int work(struct queue *q);

      <code>
      """
    When I run cchecker with "--tools rules --json $DIR/pop.c -- -I../include"
    Then the exit code is 1
    And the output includes:
      """
      {"code":"CC-PATH-LOCK-NOT-RELEASED","tool":"rules","file":"$DIR/pop.c","line":8,"column":<column>,
      """

    Examples:
      | case          | column | code                                                                                                                                                                                                    |
      | early return  | 5      | int pop(struct queue *q) { pthread_mutex_lock(&q->mu); if (q->n == 0) return -1; pthread_mutex_unlock(&q->mu); return 0; }                                                                             |
      | end of a void | 6      | void push(struct queue *q) { pthread_mutex_lock(&q->mu); q->n++; }                                                                                                                                      |
      | goto          | 5      | int pop(struct queue *q) { pthread_mutex_lock(&q->mu); if (work(q)) goto fail; pthread_mutex_unlock(&q->mu); return 0; fail: return -1; }                                                               |
      | break         | 5      | int pop(struct queue *q) { for (;;) { pthread_mutex_lock(&q->mu); if (work(q)) break; pthread_mutex_unlock(&q->mu); } return 0; }                                                                       |
      | continue      | 5      | int pop(struct queue *q) { for (int i = 0; i < q->n; i++) { pthread_mutex_lock(&q->mu); if (work(q)) continue; pthread_mutex_unlock(&q->mu); } return 0; }                                             |
      | switch case   | 5      | int pop(struct queue *q) { pthread_mutex_lock(&q->mu); switch (q->n) { case 0: pthread_mutex_unlock(&q->mu); case 1: q->n++; break; default: pthread_mutex_unlock(&q->mu); } return 0; }               |
      | fallthrough   | 5      | int pop(struct queue *q) { switch (q->n) { case 0: pthread_mutex_lock(&q->mu); /* fall through */ case 1: q->n++; break; } return 0; }                                                                 |
      | no default    | 5      | int pop(struct queue *q) { pthread_mutex_lock(&q->mu); switch (q->n) { case 0: pthread_mutex_unlock(&q->mu); return 0; } return 1; }                                                                    |
      | condition     | 5      | int pop(struct queue *q, int locked) { if (locked) pthread_mutex_lock(&q->mu); if (q->n) pthread_mutex_unlock(&q->mu); return 0; }                                                                      |
      | passed field  | 5      | int pop(struct queue *q) { if (q->n) pthread_mutex_lock(&q->mu); work(q); if (q->n) pthread_mutex_unlock(&q->mu); return 0; }                                                                           |
      | changed flag  | 5      | int pop(struct queue *q, int locked) { if (locked) pthread_mutex_lock(&q->mu); locked = work(q); if (locked) pthread_mutex_unlock(&q->mu); return 0; }                                                  |
      | ternary       | 5      | int pop(struct queue *q) { pthread_mutex_lock(&q->mu); return q->n ? (pthread_mutex_unlock(&q->mu), 1) : 0; }                                                                                           |
      | statement expression | 5 | int pop(struct queue *q) { pthread_mutex_lock(&q->mu); int n = ({ int k = q->n; if (k == 0) return -1; k; }); pthread_mutex_unlock(&q->mu); return n; }                                              |
      | computed goto | 5      | int pop(struct queue *q) { void *next = &&out; pthread_mutex_lock(&q->mu); goto *next; pthread_mutex_unlock(&q->mu); out: return 0; }                                                                   |
      | elvis         | 5      | int pop(struct queue *q) { pthread_mutex_lock(&q->mu); return q->n ?: (pthread_mutex_unlock(&q->mu), 0); }                                                                                              |
      | flag by address | 23   | int flip(int *x); int pop(struct queue *q, int locked) { if (locked) pthread_mutex_lock(&q->mu); flip(&locked); if (locked) pthread_mutex_unlock(&q->mu); return 0; }                                  |
      | nested break  | 5      | int pop(struct queue *q) { for (;;) { for (int i = 0; i < q->n; i++) { pthread_mutex_lock(&q->mu); if (work(q)) break; pthread_mutex_unlock(&q->mu); } return 0; } }                                      |

  Scenario: A pointer freed through its address forgets the condition on it, and is freed or null
    Given the C file "pop.c" holds:
      """
      #include <pthread.h>
      #include <stdlib.h>
      #include "cchecker.h"

      struct queue { pthread_mutex_t mu; };
      void zap(CC_FREES char **p);

      int pop(struct queue *q) {
        CC_OWNS char *b = malloc(8);
        if (b)
          pthread_mutex_lock(&q->mu);
        zap(&b);
        if (b)
          pthread_mutex_unlock(&q->mu);
        return 0;
      }
      """
    When I run cchecker with "--tools rules --json $DIR/pop.c -- -I../include"
    Then the exit code is 1
    And the output includes:
      """
      {"code":"CC-PATH-LOCK-NOT-RELEASED","tool":"rules","file":"$DIR/pop.c","line":8,"column":5,
      """
    And the output does not include:
      """
      CC-OWN-USE-AFTER-FREE
      """
    And the output does not include:
      """
      CC-OWN-LEAK
      """
    And the output does not include:
      """
      CC-OWN-DOUBLE-FREE
      """

  Scenario Outline: A lock released on every path passes (<case>)
    Given the C file "pop.c" holds:
      """
      #include "pthread.h" /* found in the system folders */
      #include "stdlib.h"
      #include "cchecker.h"

      struct queue { pthread_mutex_t mu; pthread_cond_t cv; int n; };
      int work(struct queue *q);

      <code>
      """
    When I run cchecker with "--tools rules --json $DIR/pop.c -- -I../include"
    Then the exit code is 0

    Examples:
      | case              | code                                                                                                                                                                                                                       |
      | if and else       | int pop(struct queue *q) { pthread_mutex_lock(&q->mu); int n = q->n; if (n == 0) { pthread_mutex_unlock(&q->mu); return -1; } else { q->n--; } pthread_mutex_unlock(&q->mu); return n; }                                   |
      | goto fail         | int pop(struct queue *q) { pthread_mutex_lock(&q->mu); if (work(q)) goto fail; pthread_mutex_unlock(&q->mu); return 0; fail: pthread_mutex_unlock(&q->mu); return -1; }                                                   |
      | break, continue   | int pop(struct queue *q) { for (int i = 0; i < q->n; i++) { pthread_mutex_lock(&q->mu); if (work(q)) { pthread_mutex_unlock(&q->mu); continue; } if (i > 3) { pthread_mutex_unlock(&q->mu); break; } pthread_mutex_unlock(&q->mu); } return 0; } |
      | fallthrough       | int pop(struct queue *q) { pthread_mutex_lock(&q->mu); switch (q->n) { case 0: q->n++; /* fall through */ case 1: pthread_mutex_unlock(&q->mu); break; default: pthread_mutex_unlock(&q->mu); } return 0; }               |
      | while and do      | int pop(struct queue *q) { do { pthread_mutex_lock(&q->mu); q->n--; pthread_mutex_unlock(&q->mu); } while (work(q)); while (q->n) { pthread_mutex_lock(&q->mu); pthread_mutex_unlock(&q->mu); } return 0; }               |
      | abort             | void check(struct queue *q) { pthread_mutex_lock(&q->mu); if (q->n >= 0) { pthread_mutex_unlock(&q->mu); return; } abort(); }                                                                                              |
      | __builtin_abort   | void check(struct queue *q) { pthread_mutex_lock(&q->mu); if (q->n >= 0) { pthread_mutex_unlock(&q->mu); return; } __builtin_abort(); }                                                                                    |
      | _Noreturn         | _Noreturn void die(struct queue *q); void check(struct queue *q) { pthread_mutex_lock(&q->mu); if (q->n >= 0) { pthread_mutex_unlock(&q->mu); return; } die(q); }                                                          |
      | CC_NORETURN       | CC_NORETURN void fail(struct queue *q); void check(struct queue *q) { pthread_mutex_lock(&q->mu); if (q->n >= 0) { pthread_mutex_unlock(&q->mu); return; } fail(q); }                                                      |
      | cleanup           | CC_RELEASES(*m) static void drop(pthread_mutex_t **m) { pthread_mutex_unlock(*m); } int pop(struct queue *q) { pthread_mutex_t *held __attribute__((cleanup(drop))) = &q->mu; pthread_mutex_lock(held); if (q->n == 0) return -1; return 0; } |
      | same condition    | int pop(struct queue *q, int locked) { if (locked) pthread_mutex_lock(&q->mu); work(q); if (!locked) return 1; pthread_mutex_unlock(&q->mu); return 0; }                                                                  |
      | trylock           | int pop(struct queue *q) { if (pthread_mutex_trylock(&q->mu) != 0) return -1; q->n--; pthread_mutex_unlock(&q->mu); return 0; }                                                                                            |
      | checked lock      | int pop(struct queue *q) { if (pthread_mutex_lock(&q->mu)) return -1; q->n--; pthread_mutex_unlock(&q->mu); return 0; }                                                                                                    |
      | condition wait    | int pop(struct queue *q) { pthread_mutex_lock(&q->mu); while (q->n == 0) pthread_cond_wait(&q->cv, &q->mu); q->n--; pthread_mutex_unlock(&q->mu); return 0; }                                                             |
      | drop and retake   | int pop(struct queue *q) { pthread_mutex_unlock(&q->mu); work(q); pthread_mutex_lock(&q->mu); return 0; }                                                                                                                  |
      | local alias       | int pop(struct queue *q) { pthread_mutex_t *m = &q->mu; pthread_mutex_lock(m); q->n--; pthread_mutex_unlock(&q->mu); return 0; }                                                                                           |
      | ternary           | int pop(struct queue *q) { pthread_mutex_lock(&q->mu); return q->n ? (pthread_mutex_unlock(&q->mu), 1) : (pthread_mutex_unlock(&q->mu), 0); }                                                                              |
      | and               | int pop(struct queue *q) { if (q->n > 0 && pthread_mutex_trylock(&q->mu) == 0) { q->n--; pthread_mutex_unlock(&q->mu); } return 0; }                                                                                       |
      | or                | int pop(struct queue *q) { if (q->n == 0 \|\| pthread_mutex_trylock(&q->mu) != 0) return -1; q->n--; pthread_mutex_unlock(&q->mu); return 0; }                                                                            |
      | do while 0        | int pop(struct queue *q) { do { pthread_mutex_lock(&q->mu); } while (0); q->n--; pthread_mutex_unlock(&q->mu); return 0; }                                                                                                 |
      | struct by value   | CC_RELEASES(q->mu) void leave(struct queue *q); struct queue box; int pop(void) { pthread_mutex_lock(&box.mu); box.n--; leave(&box); return 0; }                                                                           |
      | field by address  | int pop(struct queue *q) { int take = q->n; if (take) pthread_mutex_lock(&q->mu); work(q); if (take) pthread_mutex_unlock(&q->mu); return 0; }                                                                             |
      | noreturn typedef  | typedef void fatal_fn(void) __attribute__((noreturn)); fatal_fn die; void check(struct queue *q) { pthread_mutex_lock(&q->mu); if (q->n >= 0) { pthread_mutex_unlock(&q->mu); return; } die(); }        |
      | noreturn pointer  | struct stopper { void (*stop)(void) __attribute__((noreturn)); }; void check(struct queue *q, struct stopper *s) { pthread_mutex_lock(&q->mu); if (q->n >= 0) { pthread_mutex_unlock(&q->mu); return; } s->stop(); } |
      | noreturn regparm   | void die(void) __attribute__((noreturn, regparm(1))); void check(struct queue *q) { pthread_mutex_lock(&q->mu); if (q->n >= 0) { pthread_mutex_unlock(&q->mu); return; } die(); }                                       |
      | nested break      | int pop(struct queue *q) { for (;;) { pthread_mutex_lock(&q->mu); for (int i = 0; i < q->n; i++) { if (work(q)) break; } pthread_mutex_unlock(&q->mu); if (q->n) break; } return 0; }                          |
      | nested continue   | int pop(struct queue *q) { for (int j = 0; j < 2; j++) { pthread_mutex_lock(&q->mu); for (int i = 0; i < q->n; i++) { if (work(q)) continue; q->n--; } pthread_mutex_unlock(&q->mu); } return 0; }             |
      | switch in a loop  | int pop(struct queue *q) { for (int i = 0; i < q->n; i++) { pthread_mutex_lock(&q->mu); switch (work(q)) { case 0: break; default: pthread_mutex_unlock(&q->mu); continue; } pthread_mutex_unlock(&q->mu); } return 0; } |

  Scenario Outline: The result of a trylock kept in a variable holds the lock where it says the call worked (<case>)
    Given the C file "try.c" holds:
      """
      #include <errno.h>
      #include <pthread.h>
      #include <stdbool.h>
      struct queue { pthread_mutex_t mu; int n; };
      int work(struct queue *q);

      <code>
      """
    When I run cchecker with "--tools rules --json $DIR/try.c"
    Then the exit code is <exit>
    And the output <found>:
      """
      <finding>
      """

    Examples:
      | case                           | code                                                                                                                                                       | exit | found            | finding                                                                         |
      | stored, tested                 | int pop(struct queue *q) { int r = pthread_mutex_trylock(&q->mu); if (r == 0) { q->n--; pthread_mutex_unlock(&q->mu); } return 0; }                      | 0    | does not include | CC-PATH-LOCK                                                                    |
      | stored, no unlock              | int pop(struct queue *q) { int r = pthread_mutex_trylock(&q->mu); if (r == 0) { q->n--; } return 0; }                                                       | 1    | includes         | "code":"CC-PATH-LOCK-NOT-RELEASED","tool":"rules","file":"$DIR/try.c","line":7 |
      | direct, tested                 | int pop(struct queue *q) { if (pthread_mutex_trylock(&q->mu) == 0) { q->n--; pthread_mutex_unlock(&q->mu); } return 0; }                                  | 0    | does not include | CC-PATH-LOCK                                                                    |
      | direct, no unlock              | int pop(struct queue *q) { if (pthread_mutex_trylock(&q->mu) == 0) { q->n--; } return 0; }                                                                 | 1    | includes         | "code":"CC-PATH-LOCK-NOT-RELEASED","tool":"rules","file":"$DIR/try.c","line":7 |
      | stored, reassigned             | int pop(struct queue *q) { int r = pthread_mutex_trylock(&q->mu); r = work(q); if (r == 0) { q->n--; pthread_mutex_unlock(&q->mu); } return 0; }         | 1    | includes         | "code":"CC-PATH-LOCK-NOT-HELD","tool":"rules","file":"$DIR/try.c","line":7     |
      | assigned later                 | int pop(struct queue *q) { int r; work(q); r = pthread_mutex_trylock(&q->mu); if (r == 0) { q->n--; pthread_mutex_unlock(&q->mu); } return 0; }          | 0    | does not include | CC-PATH-LOCK                                                                    |
      | assigned later, reassigned     | int pop(struct queue *q) { int r; r = pthread_mutex_trylock(&q->mu); r = 0; if (r == 0) { q->n--; pthread_mutex_unlock(&q->mu); } return 0; }            | 1    | includes         | "code":"CC-PATH-LOCK-NOT-HELD","tool":"rules","file":"$DIR/try.c","line":7     |
      | failure returns first          | int pop(struct queue *q) { int r = pthread_mutex_trylock(&q->mu); if (r != 0) return r; q->n--; pthread_mutex_unlock(&q->mu); return 0; }                | 0    | does not include | CC-PATH-LOCK                                                                    |
      | success returns first          | int pop(struct queue *q) { int r = pthread_mutex_trylock(&q->mu); if (r == 0) return r; q->n--; pthread_mutex_unlock(&q->mu); return 0; }                | 1    | includes         | "code":"CC-PATH-LOCK-NOT-RELEASED","tool":"rules","file":"$DIR/try.c","line":7 |
      | failure tested bare            | int pop(struct queue *q) { int r = pthread_mutex_trylock(&q->mu); if (r) return r; q->n--; pthread_mutex_unlock(&q->mu); return 0; }                      | 0    | does not include | CC-PATH-LOCK                                                                    |
      | success tested with !          | int pop(struct queue *q) { int r = pthread_mutex_trylock(&q->mu); if (!r) return r; q->n--; pthread_mutex_unlock(&q->mu); return 0; }                     | 1    | includes         | "code":"CC-PATH-LOCK-NOT-RELEASED","tool":"rules","file":"$DIR/try.c","line":7 |
      | busy returns first             | int pop(struct queue *q) { int r = pthread_mutex_trylock(&q->mu); if (r == EBUSY) return -1; if (r != 0) return r; q->n--; pthread_mutex_unlock(&q->mu); return 0; } | 0 | does not include | CC-PATH-LOCK                                                   |
      | not busy returns first         | int pop(struct queue *q) { int r = pthread_mutex_trylock(&q->mu); if (r != EBUSY) return r; q->n--; pthread_mutex_unlock(&q->mu); return 0; }           | 1    | includes         | "code":"CC-PATH-LOCK-NOT-RELEASED","tool":"rules","file":"$DIR/try.c","line":7 |
      | tested twice                   | int pop(struct queue *q) { int r = pthread_mutex_trylock(&q->mu); work(q); if (r == 0) q->n--; work(q); if (r == 0) pthread_mutex_unlock(&q->mu); return 0; } | 0 | does not include | CC-PATH-LOCK                                                                 |
      | tested twice, the wrong way    | int pop(struct queue *q) { int r = pthread_mutex_trylock(&q->mu); work(q); if (r == 0) q->n--; work(q); if (r != 0) pthread_mutex_unlock(&q->mu); return 0; } | 1 | includes        | "code":"CC-PATH-LOCK-NOT-HELD","tool":"rules","file":"$DIR/try.c","line":7    |
      | checked lock stored            | int pop(struct queue *q) { int r = pthread_mutex_lock(&q->mu); if (r != 0) return r; q->n--; pthread_mutex_unlock(&q->mu); return 0; }                   | 0    | does not include | CC-PATH-LOCK                                                                    |
      | checked lock stored, wrong way | int pop(struct queue *q) { int r = pthread_mutex_lock(&q->mu); if (r == 0) return r; q->n--; pthread_mutex_unlock(&q->mu); return 0; }                   | 1    | includes         | "code":"CC-PATH-LOCK-NOT-RELEASED","tool":"rules","file":"$DIR/try.c","line":7 |
      | checked lock stored, untested  | int pop(struct queue *q) { int r = pthread_mutex_lock(&q->mu); (void)r; q->n--; pthread_mutex_unlock(&q->mu); return 0; }                                 | 0    | does not include | CC-PATH-LOCK                                                                    |
      | checked lock untested, no unlock | int pop(struct queue *q) { int r = pthread_mutex_lock(&q->mu); (void)r; q->n--; return 0; }                                                             | 1    | includes         | "code":"CC-PATH-LOCK-NOT-RELEASED","tool":"rules","file":"$DIR/try.c","line":7 |
      | checked lock set, then returned | int pop(struct queue *q) { int ret = 0; ret = pthread_mutex_lock(&q->mu); work(q); pthread_mutex_unlock(&q->mu); return ret; }                           | 0    | does not include | CC-PATH-LOCK                                                                    |
      | checked lock set, no unlock    | int pop(struct queue *q) { int ret = 0; ret = pthread_mutex_lock(&q->mu); work(q); return ret; }                                                           | 1    | includes         | "code":"CC-PATH-LOCK-NOT-RELEASED","tool":"rules","file":"$DIR/try.c","line":7 |
      | checked lock, result overwritten | int pop(struct queue *q) { int rc = pthread_mutex_lock(&q->mu); work(q); pthread_mutex_unlock(&q->mu); rc = 0; return rc; }                             | 0    | does not include | CC-PATH-LOCK                                                                    |
      | two checked locks into one result | int pop(struct queue *q, pthread_mutex_t *b) { int rc = pthread_mutex_lock(&q->mu); work(q); pthread_mutex_unlock(&q->mu); rc = pthread_mutex_lock(b); work(q); pthread_mutex_unlock(b); return rc; } | 0 | does not include | CC-PATH-LOCK                                   |
      | checked lock in a loop         | int pop(struct queue *q, int n) { int err = 0; for (int i = 0; i < n; i++) { err = pthread_mutex_lock(&q->mu); work(q); pthread_mutex_unlock(&q->mu); } return err; } | 0 | does not include | CC-PATH-LOCK                                          |
      | switch on the result           | int pop(struct queue *q) { int r = pthread_mutex_trylock(&q->mu); switch (r) { case 0: q->n--; pthread_mutex_unlock(&q->mu); return 0; case EBUSY: return 1; default: return -1; } } | 0 | does not include | CC-PATH-LOCK                      |
      | switch, unlock on EBUSY        | int pop(struct queue *q) { int r = pthread_mutex_trylock(&q->mu); switch (r) { case 0: q->n--; pthread_mutex_unlock(&q->mu); return 0; case EBUSY: pthread_mutex_unlock(&q->mu); return 1; default: return -1; } } | 1 | includes | "code":"CC-PATH-LOCK-NOT-HELD","tool":"rules","file":"$DIR/try.c","line":7 |
      | result copied once             | int pop(struct queue *q) { int r = pthread_mutex_trylock(&q->mu); int busy = r; if (!busy) { q->n--; pthread_mutex_unlock(&q->mu); } return 0; }        | 0    | does not include | CC-PATH-LOCK                                                                    |
      | result copied, wrong way       | int pop(struct queue *q) { int r = pthread_mutex_trylock(&q->mu); int busy = r; if (busy) { q->n--; pthread_mutex_unlock(&q->mu); } return 0; }         | 1    | includes         | "code":"CC-PATH-LOCK-NOT-HELD","tool":"rules","file":"$DIR/try.c","line":7     |
      | kept where its address is lent | int pop(struct queue *q) { int r; int *p = &r; r = pthread_mutex_trylock(&q->mu); *p = 0; if (r == 0) { q->n--; pthread_mutex_unlock(&q->mu); } return 0; } | 1 | includes     | "code":"CC-PATH-LOCK-NOT-HELD","tool":"rules","file":"$DIR/try.c","line":7     |
      | flag set to a constant         | int pop(struct queue *q) { int stop = 0; pthread_mutex_lock(&q->mu); work(q); if (stop) return 1; pthread_mutex_unlock(&q->mu); return 0; }               | 0    | does not include | CC-PATH-LOCK                                                                    |
      | flag written through a pointer | int pop(struct queue *q) { int locked; int *p = &locked; locked = 0; pthread_mutex_lock(&q->mu); *p = 1; if (!locked) pthread_mutex_unlock(&q->mu); return 0; } | 1 | includes | "code":"CC-PATH-LOCK-NOT-RELEASED","tool":"rules","file":"$DIR/try.c","line":7 |
      | flag lent in a struct, released | struct waiter { int *done; }; void submit(struct waiter *w); int pop(struct queue *q) { int done; struct waiter w = { &done }; done = 0; pthread_mutex_lock(&q->mu); submit(&w); if (done) { pthread_mutex_unlock(&q->mu); return 1; } pthread_mutex_unlock(&q->mu); return 0; } | 0 | does not include | CC-PATH-LOCK |
      | flag lent in a struct          | struct waiter { int *done; }; void submit(struct waiter *w); int pop(struct queue *q) { int done; struct waiter w = { &done }; done = 0; pthread_mutex_lock(&q->mu); submit(&w); if (done) return 1; pthread_mutex_unlock(&q->mu); return 0; } | 1 | includes | "code":"CC-PATH-LOCK-NOT-RELEASED","tool":"rules","file":"$DIR/try.c","line":7 |
      | volatile flag                  | int pop(struct queue *q) { volatile int stop = 0; pthread_mutex_lock(&q->mu); work(q); if (stop) return 1; pthread_mutex_unlock(&q->mu); return 0; }      | 1    | includes         | "code":"CC-PATH-LOCK-NOT-RELEASED","tool":"rules","file":"$DIR/try.c","line":7 |
      | static flag                    | int pop(struct queue *q) { static int once; once = 0; pthread_mutex_lock(&q->mu); work(q); if (once) return 1; pthread_mutex_unlock(&q->mu); return 0; } | 1    | includes         | "code":"CC-PATH-LOCK-NOT-RELEASED","tool":"rules","file":"$DIR/try.c","line":7 |
      | stored, never tested           | int pop(struct queue *q) { int r = pthread_mutex_trylock(&q->mu); work(q); pthread_mutex_unlock(&q->mu); return 0; }                                       | 0    | does not include | CC-PATH-LOCK                                                                    |
      | lent flag tested twice         | int pop(struct queue *q) { int busy = work(q); int *p = &busy; if (!busy) pthread_mutex_lock(&q->mu); work(q); if (!busy) pthread_mutex_unlock(&q->mu); return *p; } | 0 | does not include | CC-PATH-LOCK                                                      |
      | lent flag written through its pointer | int pop(struct queue *q) { int busy = work(q); int *p = &busy; if (!busy) pthread_mutex_lock(&q->mu); *p = work(q); if (!busy) pthread_mutex_unlock(&q->mu); return 0; } | 1 | includes | "code":"CC-PATH-LOCK-NOT-RELEASED","tool":"rules","file":"$DIR/try.c","line":7 |
      | copy of a flag                 | int pop(struct queue *q) { int v = work(q); int snap = v; if (!snap) pthread_mutex_lock(&q->mu); work(q); if (!v) pthread_mutex_unlock(&q->mu); return 0; } | 0 | does not include | CC-PATH-LOCK                                                    |
      | copy of a static flag          | int pop(struct queue *q) { static int st = 0; int busy = st; if (!busy) pthread_mutex_lock(&q->mu); work(q); if (!st) pthread_mutex_unlock(&q->mu); return 0; } | 1 | includes | "code":"CC-PATH-LOCK-NOT-RELEASED","tool":"rules","file":"$DIR/try.c","line":7 |
      | copy of a volatile flag        | int pop(struct queue *q) { volatile int v = work(q); int snap = v; if (!snap) pthread_mutex_lock(&q->mu); work(q); if (!v) pthread_mutex_unlock(&q->mu); return 0; } | 1 | includes | "code":"CC-PATH-LOCK-NOT-RELEASED","tool":"rules","file":"$DIR/try.c","line":7 |

  Scenario: The path of a trylock kept in a variable shows its take and the test of the result as the code wrote it
    Given the C file "try.c" holds:
      """
      #include <pthread.h>

      struct queue { pthread_mutex_t mu; int n; };

      int pop(struct queue *q) {
        int r = pthread_mutex_trylock(&q->mu);
        if (r == 0)
          q->n--;
        return 0;
      }
      """
    When I run cchecker with "--tools rules --json $DIR/try.c"
    Then the exit code is 1
    And the output includes:
      """
      "path":["6:11 takes q->mu","7:7 true","9:3 returns"]
      """

  Scenario: The path of a release after a failed trylock starts where the call failed
    Given the C file "try.c" holds:
      """
      #include <pthread.h>

      struct queue { pthread_mutex_t mu; int n; };

      int pop(struct queue *q) {
        int r = pthread_mutex_trylock(&q->mu);
        if (r != 0)
          pthread_mutex_unlock(&q->mu);
        return 0;
      }
      """
    When I run cchecker with "--tools rules --json $DIR/try.c"
    Then the exit code is 1
    And the output includes:
      """
      "path":["6:11 fails","7:7 true","8:5 releases q->mu","9:3 returns"]
      """

  Scenario Outline: A helper that takes or releases a lock by a flag, or tries it, does so on that side only (<case>)
    Given the C file "cond.c" holds:
      """
      #include <pthread.h>
      #include <stdbool.h>
      #include "cchecker.h"
      struct queue { pthread_mutex_t mu; int n; };
      CC_ACQUIRES_IF(q->mu, *locked) void lock_if(struct queue *q, bool *locked);
      CC_RELEASES_IF(q->mu, locked) void unlock_if(struct queue *q, bool locked);
      CC_TRIES(q->mu) int try_lock(struct queue *q);
      int work(struct queue *q);

      <code>
      """
    When I run cchecker with "--tools rules --json $DIR/cond.c -- -I../include"
    Then the exit code is <exit>
    And the output <found>:
      """
      <finding>
      """

    Examples:
      | case                                | code                                                                                                                                                                         | exit | found            | finding                                                                          |
      | flag tested, released               | int pop(struct queue *q) { bool locked; lock_if(q, &locked); q->n--; if (locked) pthread_mutex_unlock(&q->mu); return 0; }                                                 | 0    | does not include | CC-PATH-LOCK                                                                     |
      | flag never tested                   | int pop(struct queue *q) { bool locked; lock_if(q, &locked); q->n--; return 0; }                                                                                             | 1    | includes         | "code":"CC-PATH-LOCK-NOT-RELEASED","tool":"rules","file":"$DIR/cond.c","line":10 |
      | released whatever the flag          | int pop(struct queue *q) { bool locked; lock_if(q, &locked); q->n--; pthread_mutex_unlock(&q->mu); return 0; }                                                               | 1    | includes         | "code":"CC-PATH-LOCK-NOT-HELD","tool":"rules","file":"$DIR/cond.c","line":10     |
      | released by the flag                | int pop(struct queue *q) { bool locked; lock_if(q, &locked); q->n--; unlock_if(q, locked); return 0; }                                                                       | 0    | does not include | CC-PATH-LOCK                                                                     |
      | released by another flag            | int pop(struct queue *q, bool held) { bool locked; lock_if(q, &locked); q->n--; unlock_if(q, held); return 0; }                                                              | 1    | includes         | "code":"CC-PATH-LOCK-NOT-RELEASED","tool":"rules","file":"$DIR/cond.c","line":10 |
      | released by a flag, nothing taken   | void drop(struct queue *q, bool held) { unlock_if(q, held); }                                                                                                                | 1    | includes         | "code":"CC-PATH-LOCK-NOT-HELD","tool":"rules","file":"$DIR/cond.c","line":10     |
      | flag set where it took the lock     | int pop(struct queue *q) { bool locked; lock_if(q, &locked); if (!locked && q->n) { pthread_mutex_lock(&q->mu); locked = true; } work(q); unlock_if(q, locked); return 0; } | 0    | does not include | CC-PATH-LOCK                                                                     |
      | flag not set where it took the lock | int pop(struct queue *q) { bool locked; lock_if(q, &locked); if (!locked && q->n) pthread_mutex_lock(&q->mu); work(q); unlock_if(q, locked); return 0; }                   | 1    | includes         | "code":"CC-PATH-LOCK-NOT-RELEASED","tool":"rules","file":"$DIR/cond.c","line":10 |
      | constant flag                       | int pop(struct queue *q) { pthread_mutex_lock(&q->mu); work(q); unlock_if(q, true); return 0; }                                                                             | 0    | does not include | CC-PATH-LOCK                                                                     |
      | constant flag, nothing taken        | int pop(struct queue *q) { work(q); unlock_if(q, 1); return 0; }                                                                                                             | 1    | includes         | "code":"CC-PATH-LOCK-NOT-HELD","tool":"rules","file":"$DIR/cond.c","line":10     |
      | flag written after the take         | int pop(struct queue *q) { bool locked; lock_if(q, &locked); locked = work(q); unlock_if(q, locked); return 0; }                                                            | 1    | includes         | "code":"CC-PATH-LOCK-NOT-RELEASED","tool":"rules","file":"$DIR/cond.c","line":10 |
      | flag lent elsewhere                 | int pop(struct queue *q) { bool locked; bool *p = &locked; lock_if(q, &locked); *p = false; if (locked) pthread_mutex_unlock(&q->mu); return 0; }                          | 1    | includes         | "code":"CC-PATH-LOCK-NOT-RELEASED","tool":"rules","file":"$DIR/cond.c","line":10 |
      | volatile flag                       | int pop(struct queue *q) { volatile bool locked; lock_if(q, (bool *)&locked); if (locked) pthread_mutex_unlock(&q->mu); return 0; }                                        | 1    | includes         | "code":"CC-PATH-LOCK-NOT-RELEASED","tool":"rules","file":"$DIR/cond.c","line":10 |
      | flag in a field                     | struct box { bool locked; }; int pop(struct queue *q, struct box *b) { lock_if(q, &b->locked); if (b->locked) pthread_mutex_unlock(&q->mu); return 0; }                   | 1    | includes         | "code":"CC-PATH-LOCK-NOT-RELEASED","tool":"rules","file":"$DIR/cond.c","line":10 |
      | tried, tested                       | int pop(struct queue *q) { if (try_lock(q) == 0) { q->n--; pthread_mutex_unlock(&q->mu); } return 0; }                                                                      | 0    | does not include | CC-PATH-LOCK                                                                     |
      | tried, kept                         | int pop(struct queue *q) { int r = try_lock(q); if (r) return r; q->n--; pthread_mutex_unlock(&q->mu); return 0; }                                                          | 0    | does not include | CC-PATH-LOCK                                                                     |
      | tried, no unlock                    | int pop(struct queue *q) { if (!try_lock(q)) q->n--; return 0; }                                                                                                             | 1    | includes         | "code":"CC-PATH-LOCK-NOT-RELEASED","tool":"rules","file":"$DIR/cond.c","line":10 |
      | tried, released where it failed     | int pop(struct queue *q) { if (try_lock(q)) pthread_mutex_unlock(&q->mu); return 0; }                                                                                        | 1    | includes         | "code":"CC-PATH-LOCK-NOT-HELD","tool":"rules","file":"$DIR/cond.c","line":10     |
      | tried, kept and never tested        | int pop(struct queue *q) { int r = try_lock(q); work(q); pthread_mutex_unlock(&q->mu); return r; }                                                                           | 0    | does not include | CC-PATH-LOCK                                                                     |

  Scenario: The path of a helper that takes a lock by a flag shows the take, and where it did not take it
    Given the C file "cond.c" holds:
      """
      #include <pthread.h>
      #include <stdbool.h>
      #include "cchecker.h"
      struct queue { pthread_mutex_t mu; int n; };
      CC_ACQUIRES_IF(q->mu, *locked) void lock_if(struct queue *q, bool *locked);

      int pop(struct queue *q) {
        bool locked;
        lock_if(q, &locked);
        if (q->n)
          return 1;
        pthread_mutex_unlock(&q->mu);
        return 0;
      }
      """
    When I run cchecker with "--tools rules --json $DIR/cond.c -- -I../include"
    Then the exit code is 1
    And the output includes:
      """
      "path":["9:3 takes q->mu","10:7 true","11:5 returns"]
      """
    And the output includes:
      """
      "path":["9:3 does not take q->mu","10:7 false","12:3 releases q->mu","13:3 returns"]
      """

  Scenario Outline: A lock mark of a function that cannot be read is an error of the tool (<case>)
    Given the C file "marks.c" holds:
      """
      #include "pthread.h" /* found in the system folders */
      #include "cchecker.h"
      struct queue { pthread_mutex_t mu; int n; };

      <code>
      void touch(void) { }
      """
    When I run cchecker with "--tools rules --json $DIR/marks.c -- -I../include"
    Then the exit code is 2
    And the output includes:
      """
      "errors":[{"tool":"rules","file":"$DIR/marks.c","message":"<message>"}]
      """

    Examples:
      | case                         | code                                                                         | message                                                                                          |
      | a flag that is no parameter  | CC_ACQUIRES_IF(q->mu, *done) void lock_if(struct queue *q, int *locked);     | lock_if: CC_ACQUIRES_IF(lock, *flag) needs a parameter as its flag: acquires_if(q->mu, *done)    |
      | a flag not through a pointer | CC_ACQUIRES_IF(q->mu, locked) void lock_if(struct queue *q, int *locked);    | lock_if: CC_ACQUIRES_IF(lock, *flag) needs a parameter as its flag: acquires_if(q->mu, locked)   |
      | no flag                      | CC_RELEASES_IF(q->mu) void unlock_if(struct queue *q, int locked);           | unlock_if: CC_RELEASES_IF(lock, flag) needs a parameter as its flag: releases_if(q->mu)          |
      | a flag through a pointer     | CC_RELEASES_IF(q->mu, *locked) void unlock_if(struct queue *q, int *locked); | unlock_if: CC_RELEASES_IF(lock, flag) needs a parameter as its flag: releases_if(q->mu, *locked) |
      | two locks tried              | CC_TRIES(q->mu, q->n) int try_lock(struct queue *q);                         | try_lock: CC_TRIES(lock) names one lock: tries(q->mu, q->n)                                      |

  Scenario Outline: A lock held at a call that may jump out is not released on that way out (<case>)
    Given the C file "jump.c" holds:
      """
      #include "pthread.h" /* found in the system folders */
      #include "cchecker.h"

      struct queue { pthread_mutex_t mu; int n; };
      <mark> int check_size(int n); CC_RELEASES(*m) static void drop(pthread_mutex_t **m) { pthread_mutex_unlock(*m); }

      int push(struct queue *q, int n) { <body> }
      """
    And the file "cchecker.toml" holds:
      """
      [assume]
      <list>
      """
    When I run cchecker in its folder with "--tools rules --json jump.c -- -I../../../include"
    Then the exit code is <exit>
    And the output <found>:
      """
      "CC-PATH-LOCK-NOT-RELEASED"
      """
    And the output <found>:
      """
      <last>
      """

    Examples:
      | case          | mark                    | list                      | body                                                                                                                      | exit | found            | last                                                      |
      | marked        | CC_MAY_JUMP             |                           | pthread_mutex_lock(&q->mu); q->n += check_size(n); pthread_mutex_unlock(&q->mu); return 0;                                | 1    | includes         | "path":["7:36 takes q->mu","7:72 may jump in check_size"] |
      | listed        |                         | may_jump = ["check_size"] | pthread_mutex_lock(&q->mu); q->n += check_size(n); pthread_mutex_unlock(&q->mu); return 0;                                | 1    | includes         | "path":["7:36 takes q->mu","7:72 may jump in check_size"] |
      | cleanup       | CC_MAY_JUMP             |                           | pthread_mutex_t *held __attribute__((cleanup(drop))) = &q->mu; pthread_mutex_lock(held); q->n += check_size(n); return 0; | 1    | includes         | may jump in check_size"]                                  |
      | not marked    |                         |                           | pthread_mutex_lock(&q->mu); q->n += check_size(n); pthread_mutex_unlock(&q->mu); return 0;                                | 0    | does not include | may jump in check_size                                    |
      | checked first | CC_MAY_JUMP             |                           | int k = check_size(n); pthread_mutex_lock(&q->mu); q->n += k; pthread_mutex_unlock(&q->mu); return 0;                     | 0    | does not include | may jump in check_size                                    |
      | jumps         | CC_JUMPS                |                           | pthread_mutex_lock(&q->mu); q->n += check_size(n); pthread_mutex_unlock(&q->mu); return 0;                                | 1    | includes         | "path":["7:36 takes q->mu","7:72 jumps in check_size"]    |
      | listed jumps  |                         | jumps = ["check_size"]    | pthread_mutex_lock(&q->mu); q->n += check_size(n); pthread_mutex_unlock(&q->mu); return 0;                                | 1    | includes         | "path":["7:36 takes q->mu","7:72 jumps in check_size"]    |
      | never returns | CC_NORETURN CC_MAY_JUMP |                           | pthread_mutex_lock(&q->mu); q->n += check_size(n); pthread_mutex_unlock(&q->mu); return 0;                                | 1    | includes         | "path":["7:36 takes q->mu","7:72 jumps in check_size"]    |
      | in a loop     | CC_JUMPS                |                           | pthread_mutex_lock(&q->mu); for (int i = 0; i < n; i++) q->n += check_size(i); pthread_mutex_unlock(&q->mu); return 0; | 1 | includes | jumps in check_size"]                                     |
      | noreturn only | CC_NORETURN             |                           | pthread_mutex_lock(&q->mu); q->n += check_size(n); pthread_mutex_unlock(&q->mu); return 0;                                | 0    | does not include | jumps in check_size                                       |
      | released      | CC_JUMPS                |                           | pthread_mutex_lock(&q->mu); if (n < 0) { pthread_mutex_unlock(&q->mu); check_size(n); } q->n += n; pthread_mutex_unlock(&q->mu); return 0; | 0 | does not include | jumps in check_size                     |

  Scenario Outline: A lock that the catcher of a jump gives back is checked on the returns only (<case>)
    Given the C file "caught.c" holds:
      """
      #include "pthread.h" /* found in the system folders */
      #include "cchecker.h"

      struct queue { pthread_mutex_t mu; int n; };
      CC_MAY_JUMP int check_size(int n); CC_JUMPS void fail(int n); static int sized(int n) { return check_size(n); }
      <mark> CC_ACQUIRES(q->mu) void take(struct queue *q);
      <mark> CC_RELEASES(q->mu) void give(struct queue *q);
      CC_PAIR(mask, unmask) CC_JUMP_RELEASES void mask(void); CC_JUMP_RELEASES void unmask(void);

      int push(struct queue *q, int n) { <body> }
      """
    And the file "cchecker.toml" holds:
      """
      [assume]
      <list>
      """
    When I run cchecker in its folder with "--tools rules --json caught.c -- -I../../../include"
    Then the exit code is <exit>
    And the output <found>:
      """
      "<code>"
      """
    And the output <found>:
      """
      <last>
      """

    Examples:
      | case                 | mark             | list                                               | body                                                                                                             | exit | code                      | found            | last                                                          |
      | marked               | CC_JUMP_RELEASES |                                                    | take(q); q->n += check_size(n); give(q); return 0;                                                               | 0    | CC-PATH-LOCK-NOT-RELEASED | does not include | may jump in check_size                                        |
      | listed               |                  | jump_releases = ["take", "give"]                   | take(q); q->n += check_size(n); give(q); return 0;                                                               | 0    | CC-PATH-LOCK-NOT-RELEASED | does not include | may jump in check_size                                        |
      | listed by file       |                  | jump_releases = ["take@caught.c", "give@caught.c"] | take(q); q->n += check_size(n); give(q); return 0;                                                               | 0    | CC-PATH-LOCK-NOT-RELEASED | does not include | may jump in check_size                                        |
      | not marked           |                  |                                                    | take(q); q->n += check_size(n); give(q); return 0;                                                               | 1    | CC-PATH-LOCK-NOT-RELEASED | includes         | may jump in check_size"]                                      |
      | one listed           |                  | jump_releases = ["take"]                           | take(q); q->n += check_size(n); give(q); return 0;                                                               | 1    | CC-PATH-LOCK-NOT-RELEASED | includes         | may jump in check_size"]                                      |
      | jumps                | CC_JUMP_RELEASES |                                                    | take(q); if (n < 0) fail(n); give(q); return 0;                                                                  | 0    | CC-PATH-LOCK-NOT-RELEASED | does not include | jumps in fail                                                 |
      | jumps, not marked    |                  |                                                    | take(q); if (n < 0) fail(n); give(q); return 0;                                                                  | 1    | CC-PATH-LOCK-NOT-RELEASED | includes         | jumps in fail"]                                               |
      | inferred             | CC_JUMP_RELEASES |                                                    | take(q); q->n += sized(n); give(q); return 0;                                                                    | 0    | CC-PATH-LOCK-NOT-RELEASED | does not include | may jump in sized                                             |
      | inferred, not marked |                  |                                                    | take(q); q->n += sized(n); give(q); return 0;                                                                    | 1    | CC-PATH-LOCK-NOT-RELEASED | includes         | may jump in sized (check_size)"]                              |
      | held at a return     | CC_JUMP_RELEASES |                                                    | take(q); q->n += check_size(n); if (n < 0) return -1; give(q); return 0;                                         | 1    | CC-PATH-LOCK-NOT-RELEASED | includes         | returns"]                                                     |
      | released             | CC_JUMP_RELEASES |                                                    | give(q); q->n += check_size(n); take(q); return 0;                                                               | 0    | CC-PATH-LOCK-NOT-HELD     | does not include | may jump in check_size                                        |
      | released, not marked |                  |                                                    | give(q); q->n += check_size(n); take(q); return 0;                                                               | 1    | CC-PATH-LOCK-NOT-HELD     | includes         | may jump in check_size"]                                      |
      | taken another way    | CC_JUMP_RELEASES |                                                    | if (n) take(q); else pthread_mutex_lock(&q->mu); q->n += check_size(n); give(q); return 0;                       | 1    | CC-PATH-LOCK-NOT-RELEASED | includes         | may jump in check_size"]                                      |
      | same class           | CC_JUMP_RELEASES |                                                    | take(q); pthread_mutex_lock(&q[1].mu); q->n += check_size(n); pthread_mutex_unlock(&q[1].mu); give(q); return 0; | 1    | CC-PATH-LOCK-NOT-RELEASED | includes         | "path":["10:45 takes q[1].mu","10:83 may jump in check_size"] |
      | pair                 | CC_JUMP_RELEASES |                                                    | mask(); q->n += check_size(n); unmask(); return 0;                                                               | 1    | CC-PATH-PAIR-NOT-RESTORED | includes         | may jump in check_size"]                                      |

  Scenario Outline: A lock held at a call of a function that reaches a jump is not released on that way out (<case>)
    Given the C file "chain.c" holds:
      """
      #include "pthread.h" /* found in the system folders */
      #include "cchecker.h"
      struct queue { pthread_mutex_t mu; int n; };
      CC_MAY_JUMP int check_size(int n);
      static int sized(int n) { return check_size(n) + 1; }
      int push(struct queue *q, int n) { <body> }
      """
    When I run cchecker with "--tools rules --json $DIR/chain.c -- -I../include"
    Then the exit code is <exit>
    And the output <found>:
      """
      may jump in sized (check_size)"]
      """

    Examples:
      | case          | body                                                                                  | exit | found            |
      | held          | pthread_mutex_lock(&q->mu); q->n += sized(n); pthread_mutex_unlock(&q->mu); return 0; | 1    | includes         |
      | checked first | int k = sized(n); pthread_mutex_lock(&q->mu); q->n += k; pthread_mutex_unlock(&q->mu); return 0; | 0 | does not include |

  Scenario: The path of a finding goes from the lock to the return that leaves it held
    Given the C file "pop.c" holds:
      """
      #include <pthread.h>

      struct queue { pthread_mutex_t mu; int n; };

      int pop(struct queue *q) {
        pthread_mutex_lock(&q->mu);
        if (q->n == 0)
          return -1;
        q->n--;
        pthread_mutex_unlock(&q->mu);
        return 0;
      }
      """
    When I run cchecker with "--tools rules --json $DIR/pop.c"
    Then the exit code is 1
    And the output includes:
      """
      "path":["6:3 takes q->mu","7:7 true","8:5 returns"]
      """

  Scenario: The path starts at the last take of a lock left held, and at the last release of a lock not held
    Given the C file "twice.c" holds:
      """
      #include <pthread.h>
      struct queue { pthread_mutex_t mu; int n; };
      int pop(struct queue *q) {
        pthread_mutex_lock(&q->mu);
        pthread_mutex_lock(&q->mu);
        pthread_mutex_unlock(&q->mu);
        return 0;
      }
      int push(struct queue *q) {
        pthread_mutex_unlock(&q->mu);
        pthread_mutex_unlock(&q->mu);
        pthread_mutex_lock(&q->mu);
        return 0;
      }
      """
    When I run cchecker with "--tools rules --json $DIR/twice.c"
    Then the exit code is 1
    And the output includes:
      """
      "path":["5:3 takes q->mu","6:3 releases q->mu","7:3 returns"]
      """
    And the output includes:
      """
      "path":["11:3 releases q->mu","12:3 takes q->mu","13:3 returns"]
      """

  Scenario: A lock released by a function that did not take it is a finding, and so is another lock left held
    Given the C file "swap.c" holds:
      """
      #include <pthread.h>

      struct queue { pthread_mutex_t mu; int n; };

      void swap(struct queue *a, struct queue *b) {
        pthread_mutex_lock(&a->mu);
        pthread_mutex_unlock(&b->mu);
      }
      """
    When I run cchecker with "--tools rules --json $DIR/swap.c"
    Then the exit code is 1
    And the output includes:
      """
      {"code":"CC-PATH-LOCK-NOT-HELD","tool":"rules","file":"$DIR/swap.c","line":5,"column":6,
      """
    And the output includes:
      """
      "path":["7:3 releases b->mu","8:1 ends"]
      """
    And the output includes:
      """
      {"code":"CC-PATH-LOCK-NOT-RELEASED","tool":"rules","file":"$DIR/swap.c","line":5,"column":6,
      """

  Scenario: Helpers that take and drop a lock for their caller are findings without CC_ACQUIRES and CC_RELEASES
    Given the C file "queue.c" holds:
      """
      #include <pthread.h>

      struct queue { pthread_mutex_t mu; int n; };

      void queue_lock(struct queue *q) { pthread_mutex_lock(&q->mu); }
      void queue_unlock(struct queue *q) { pthread_mutex_unlock(&q->mu); }
      """
    When I run cchecker with "--tools rules --json $DIR/queue.c"
    Then the exit code is 1
    And the output includes:
      """
      {"code":"CC-PATH-LOCK-NOT-RELEASED","tool":"rules","file":"$DIR/queue.c","line":5,"column":6,
      """
    And the output includes:
      """
      {"code":"CC-PATH-LOCK-NOT-HELD","tool":"rules","file":"$DIR/queue.c","line":6,"column":6,
      """

  Scenario: CC_ACQUIRES and CC_RELEASES on the prototypes carry the lock to the callers in other files
    Given the C file "queue.h" holds:
      """
      #include <pthread.h>
      #include "cchecker.h"

      struct queue { pthread_mutex_t mu; int n; };
      struct vm { struct queue *q; };

      CC_ACQUIRES(q->mu) void queue_lock(struct queue *q);
      CC_RELEASES(&q->mu) void queue_unlock(struct queue *q);
      CC_ACQUIRES(vm->q->mu) void vm_lock(struct vm *vm);
      CC_RELEASES(vm->q->mu) void vm_unlock(struct vm *vm);
      """
    And the C file "queue.c" holds:
      """
      #include "queue.h"

      void queue_lock(struct queue *q) { pthread_mutex_lock(&q->mu); }
      void queue_unlock(struct queue *q) { pthread_mutex_unlock(&q->mu); }
      void vm_lock(struct vm *vm) { queue_lock(vm->q); }
      void vm_unlock(struct vm *vm) { queue_unlock(vm->q); }
      """
    And the C file "user.c" holds:
      """
      #include "queue.h"

      int take(struct vm *vm) {
        vm_lock(vm);
        int n = vm->q->n;
        queue_unlock(vm->q);
        return n;
      }

      int leave(struct vm *vm) {
        queue_lock(vm->q);
        if (vm->q->n == 0)
          return 0;
        vm_unlock(vm);
        return 1;
      }
      """
    When I run cchecker with "--tools rules --json $DIR/queue.c $DIR/user.c -- -I../include"
    Then the exit code is 1
    And the output includes:
      """
      {"code":"CC-PATH-LOCK-NOT-RELEASED","tool":"rules","file":"$DIR/user.c","line":10,"column":5,
      """
    And the output includes:
      """
      "path":["11:3 takes vm->q->mu","12:7 true","13:5 returns"]
      """
    And the output does not include:
      """
      "line":3,"column":5
      """
    And the output does not include:
      """
      "file":"$DIR/queue.c"
      """

  Scenario: A lock taken more than twice on a path counts as taken twice, the limit that ends a loop
    Given the C file "thrice.c" holds:
      """
      #include <pthread.h>
      struct queue { pthread_mutex_t mu; int n; };
      void two(struct queue *q) {
        pthread_mutex_lock(&q->mu);
        pthread_mutex_lock(&q->mu);
        pthread_mutex_unlock(&q->mu);
        pthread_mutex_unlock(&q->mu);
      }
      void three(struct queue *q) {
        pthread_mutex_lock(&q->mu);
        pthread_mutex_lock(&q->mu);
        pthread_mutex_lock(&q->mu);
        pthread_mutex_unlock(&q->mu);
        pthread_mutex_unlock(&q->mu);
        pthread_mutex_unlock(&q->mu);
      }
      """
    When I run cchecker with "--tools rules --json $DIR/thrice.c"
    Then the exit code is 1
    And the output includes:
      """
      {"code":"CC-PATH-LOCK-NOT-HELD","tool":"rules","file":"$DIR/thrice.c","line":9,"column":6,
      """
    And the output does not include:
      """
      "line":3,
      """

  Scenario: A lock taken three times and released twice still owes a release, and a balanced twin passes
    The count clamps at two and the lock is clamped, so a path that ends with the count at zero and the lock
    clamped is a lock not released, like a pair not restored.

    Given the C file "thrice.c" holds:
      """
      #include <pthread.h>
      struct queue { pthread_mutex_t mu; int n; };
      void short_lock(struct queue *q) {
        pthread_mutex_lock(&q->mu);
        pthread_mutex_lock(&q->mu);
        pthread_mutex_lock(&q->mu);
        pthread_mutex_unlock(&q->mu);
        pthread_mutex_unlock(&q->mu);
      }
      void balanced_lock(struct queue *q) {
        pthread_mutex_lock(&q->mu);
        pthread_mutex_lock(&q->mu);
        pthread_mutex_unlock(&q->mu);
        pthread_mutex_unlock(&q->mu);
      }
      """
    When I run cchecker with "--tools rules --json $DIR/thrice.c"
    Then the exit code is 1
    And the output includes:
      """
      {"code":"CC-PATH-LOCK-NOT-RELEASED","tool":"rules","file":"$DIR/thrice.c","line":3,"column":6,
      """
    And the output does not include:
      """
      "line":10,
      """

  Scenario: A lock over-released past the floor and taken again to balance owes nothing at the exit
    The count floors at minus two, losing a release; losing one at the floor clears the clamped mark, so the
    path that balances again ends at zero unclamped, while the short twin still owes a release.

    Given the C file "floor.c" holds:
      """
      #include <pthread.h>
      struct queue { pthread_mutex_t mu; int n; };
      void overreleased(struct queue *q) {
        pthread_mutex_lock(&q->mu);
        pthread_mutex_lock(&q->mu);
        pthread_mutex_lock(&q->mu);
        pthread_mutex_unlock(&q->mu);
        pthread_mutex_unlock(&q->mu);
        pthread_mutex_unlock(&q->mu);
        pthread_mutex_unlock(&q->mu);
        pthread_mutex_unlock(&q->mu);
        pthread_mutex_lock(&q->mu);
        pthread_mutex_lock(&q->mu);
      }
      void short_lock(struct queue *q) {
        pthread_mutex_lock(&q->mu);
        pthread_mutex_lock(&q->mu);
        pthread_mutex_lock(&q->mu);
        pthread_mutex_unlock(&q->mu);
        pthread_mutex_unlock(&q->mu);
      }
      """
    When I run cchecker with "--tools rules --json $DIR/floor.c"
    Then the exit code is 1
    And the output includes:
      """
      {"code":"CC-PATH-LOCK-NOT-RELEASED","tool":"rules","file":"$DIR/floor.c","line":15,"column":6,
      """
    And the output does not include:
      """
      "line":3,
      """

  Scenario: Conditions that are not read again leave the state, so 20 independent ones stay in few states
    The conditions of a function that it tests twice are kept in the state of a path. One that no later test reads is
    dropped, so the two histories of a flag (taken and released, or neither) are one state after its last test, not
    twice the states of the flag before.

    Given the C file "flags.c" holds:
      """
      #include <pthread.h>
      struct queue { pthread_mutex_t mu; };
      int pop(struct queue *q, int a0, int a1, int a2, int a3, int a4, int a5, int a6, int a7, int a8, int a9, int a10, int a11, int a12, int a13, int a14, int a15, int a16, int a17, int a18, int a19) {
        if (a0) pthread_mutex_lock(&q->mu);
        if (a0) pthread_mutex_unlock(&q->mu);
        if (a1) pthread_mutex_lock(&q->mu);
        if (a1) pthread_mutex_unlock(&q->mu);
        if (a2) pthread_mutex_lock(&q->mu);
        if (a2) pthread_mutex_unlock(&q->mu);
        if (a3) pthread_mutex_lock(&q->mu);
        if (a3) pthread_mutex_unlock(&q->mu);
        if (a4) pthread_mutex_lock(&q->mu);
        if (a4) pthread_mutex_unlock(&q->mu);
        if (a5) pthread_mutex_lock(&q->mu);
        if (a5) pthread_mutex_unlock(&q->mu);
        if (a6) pthread_mutex_lock(&q->mu);
        if (a6) pthread_mutex_unlock(&q->mu);
        if (a7) pthread_mutex_lock(&q->mu);
        if (a7) pthread_mutex_unlock(&q->mu);
        if (a8) pthread_mutex_lock(&q->mu);
        if (a8) pthread_mutex_unlock(&q->mu);
        if (a9) pthread_mutex_lock(&q->mu);
        if (a9) pthread_mutex_unlock(&q->mu);
        if (a10) pthread_mutex_lock(&q->mu);
        if (a10) pthread_mutex_unlock(&q->mu);
        if (a11) pthread_mutex_lock(&q->mu);
        if (a11) pthread_mutex_unlock(&q->mu);
        if (a12) pthread_mutex_lock(&q->mu);
        if (a12) pthread_mutex_unlock(&q->mu);
        if (a13) pthread_mutex_lock(&q->mu);
        if (a13) pthread_mutex_unlock(&q->mu);
        if (a14) pthread_mutex_lock(&q->mu);
        if (a14) pthread_mutex_unlock(&q->mu);
        if (a15) pthread_mutex_lock(&q->mu);
        if (a15) pthread_mutex_unlock(&q->mu);
        if (a16) pthread_mutex_lock(&q->mu);
        if (a16) pthread_mutex_unlock(&q->mu);
        if (a17) pthread_mutex_lock(&q->mu);
        if (a17) pthread_mutex_unlock(&q->mu);
        if (a18) pthread_mutex_lock(&q->mu);
        if (a18) pthread_mutex_unlock(&q->mu);
        if (a19) pthread_mutex_lock(&q->mu);
        if (a19) pthread_mutex_unlock(&q->mu);
        return 0;
      }
      """
    When I run cchecker with "--tools rules --json $DIR/flags.c"
    Then the exit code is 0
    And the output includes:
      """
      "incomplete_functions":[]
      """

  Scenario: A condition that a later test reads keeps its value across the conditions that are dropped
    Given the C file "later.c" holds:
      """
      #include <pthread.h>
      struct queue { pthread_mutex_t mu; };
      void work(int n);
      int kept(struct queue *q, int a, int a0, int a1, int a2, int a3) {
        if (a) pthread_mutex_lock(&q->mu);
        if (a0) work(1);
        if (a0) work(2);
        if (a1) work(1);
        if (a1) work(2);
        if (a2) work(1);
        if (a2) work(2);
        if (a3) work(1);
        if (a3) work(2);
        if (a) pthread_mutex_unlock(&q->mu);
        return 0;
      }
      int leaks(struct queue *q, int a, int a0, int a1, int a2, int a3) {
        if (a) pthread_mutex_lock(&q->mu);
        if (a0) work(1);
        if (a0) work(2);
        if (a1) work(1);
        if (a1) work(2);
        if (a2) work(1);
        if (a2) work(2);
        if (a3) work(1);
        if (a3) work(2);
        if (a0) return 1;
        if (a) pthread_mutex_unlock(&q->mu);
        return 0;
      }
      """
    When I run cchecker with "--tools rules --json $DIR/later.c"
    Then the exit code is 1
    And the output includes:
      """
      {"code":"CC-PATH-LOCK-NOT-RELEASED","tool":"rules","file":"$DIR/later.c","line":17,
      """
    And the output does not include:
      """
      "line":4,
      """

  Scenario: A condition that a later test reads stays in the state across a loop back edge, a goto and a switch
    Given the C file "edges.c" holds:
      """
      #include <pthread.h>
      struct queue { pthread_mutex_t mu; };
      void work(int n);
      int loop(struct queue *q, int a, int b, int n) {
        if (a) pthread_mutex_lock(&q->mu);
        while (n > 0) {
          if (b) work(1);
          if (b) work(2);
          if (a) pthread_mutex_unlock(&q->mu);
          if (a) pthread_mutex_lock(&q->mu);
          n--;
        }
        if (a) pthread_mutex_unlock(&q->mu);
        return 0;
      }
      int jump(struct queue *q, int a, int b) {
        if (a) pthread_mutex_lock(&q->mu);
        if (b) goto out;
        work(1);
      out:
        if (b) work(2);
        if (a) pthread_mutex_unlock(&q->mu);
        return 0;
      }
      int pick(struct queue *q, int a, int b) {
        if (a) pthread_mutex_lock(&q->mu);
        switch (b) {
          case 0: work(1); break;
          case 1: work(2);
          default: work(3);
        }
        if (a) pthread_mutex_unlock(&q->mu);
        return 0;
      }
      """
    When I run cchecker with "--tools rules --json $DIR/edges.c"
    Then the exit code is 0

  Scenario: An annotation of a prototype counts once for a caller after the definition, whatever the names of its parameters there
    Given the C file "pop.c" holds:
      """
      #include <pthread.h>
      #include "cchecker.h"

      struct queue { pthread_mutex_t mu; int n; };

      CC_RELEASES(q->mu) static void leave(struct queue *q);

      static void leave(struct queue *queue) { pthread_mutex_unlock(&queue->mu); }

      int pop(struct queue *q) {
        pthread_mutex_lock(&q->mu);
        q->n--;
        leave(q);
        return 0;
      }
      """
    When I run cchecker with "--tools rules --json $DIR/pop.c -- -I../include"
    Then the exit code is 0

  Scenario: CC_IGNORE suppresses a finding of a path
    Given the C file "push.c" holds:
      """
      #include <pthread.h>
      #include "cchecker.h"

      struct queue { pthread_mutex_t mu; int n; };

      CC_IGNORE("CC-PATH-LOCK-NOT-RELEASED", "the caller drops it") void push(struct queue *q) {
        pthread_mutex_lock(&q->mu);
      }
      """
    When I run cchecker with "--tools rules --json $DIR/push.c -- -I../include"
    Then the exit code is 0
    And the output includes:
      """
      "reason":"the caller drops it"
      """

  Scenario: The findings of paths go into the baseline, and a run of the whole database counts them fixed
    Given the C file "push.c" holds:
      """
      #include <pthread.h>

      struct queue { pthread_mutex_t mu; int n; };

      void push(struct queue *q) { pthread_mutex_lock(&q->mu); q->n++; }
      """
    And the C file "compile_commands.json" holds:
      """
      [{"directory": ".", "file": "push.c", "arguments": ["cc", "-c", "push.c"]}]
      """
    When I run cchecker with "--tools rules -b $DIR/base.json --update-baseline -p $DIR"
    Then the exit code is 0
    When I run cchecker with "--tools rules -b $DIR/base.json --json -p $DIR"
    Then the exit code is 0
    And the output includes:
      """
      "findings":[],"baselined":1,"fixed":0
      """
    Given the C file "push.c" holds:
      """
      #include <pthread.h>

      struct queue { pthread_mutex_t mu; int n; };

      void push(struct queue *q) { pthread_mutex_lock(&q->mu); q->n++; pthread_mutex_unlock(&q->mu); }
      """
    When I run cchecker with "--tools rules -b $DIR/base.json --json -p $DIR"
    Then the exit code is 0
    And the output includes:
      """
      "findings":[],"baselined":0,"fixed":1
      """
