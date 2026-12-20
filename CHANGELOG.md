# Changelog

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [Unreleased]

### Fixed

- cchecker compiles with the Agentica versions where `GC` is a reserved name.

## [0.9.0] - 2026-12-13

### Added

- The text report names a finding's inferred root even without a call path and its `[library]` source when it has one, and counts the findings by code after the summary; `--json` gains `unknown_targets` (the targets whose flags the rules do not know) and each `suppressed` entry gains the finding's `path`, `root` and `source`.

### Changed

- Lock checks count a discarded trylock result as an acquisition, preserve failure paths for stored results, and no longer assume that ruling out one error proves success. They track more conditional lock calls and preserve scalar guards passed by value while forgetting guards a call can change through a pointer.

- CI runs on Agentica 0.35.0; the baseline file is written to a temporary file and swapped in with `Path.replace`.

- A call of a helper marked `CC_ACQUIRES(...)` counts as a take of that lock's class: `[assume] short_locks` can name a class taken only through such a helper, and the short rule judges the call by that class.

- **Breaking:** C23 `true`/`false` fold like `1`/`0` where a lock guard reads a constant, and a conflicting `[assume]` (for example `[assume] tries` naming a `CC_ACQUIRES_IF` helper) is an error (exit 2) instead of being silently dropped. Remove the conflicting `[assume]` lines after upgrading.

- A lock taken more than twice on a path with no release between counts as two and is clamped, on every lock and not only on pairs: a clamped lock at a count of zero still owes a release, and a pair restore of a clamped lock counts as its negative takes.

### Changed

- The docs moved to https://www.agentica-lang.com/cchecker/; the old agentica-lang.github.io links redirect there.
- The docs site takes the newer docs theme: the org icon, canonical URLs, breadcrumbs, search tags and a sitemap with dates.

## [0.8.0] - 2026-11-13

### Added

- `CC_ACQUIRES_IF(lock, *flag)`, `CC_RELEASES_IF(lock, flag)` and `CC_TRIES(lock)`, and `[assume] tries`: lock helpers
  that take the lock only where they set a flag (`bool *locked`), release it only where a flag is not 0, or take it
  where they return 0. A call takes the side of the flag or the result, which later tests of the flag follow.
  On the side where the helper does nothing to its lock, the rules on what runs under a lock skip its releases of its
  own lock and still read the rest of its body.

### Changed

- **Breaking:** needs Agentica 0.31.0 (`agentica = "0.31.0"` in `agentica.toml`; an older one stops with
  `PKG-AGENTICA-TOO-OLD`), and the packages `prop-0.3.0` and `native-gen-0.4.0`. CI tests with Agentica 0.31.0. The
  findings, the codes and the options are the same.

## [0.7.0] - 2026-11-12

### Changed

- **Breaking:** the result of a trylock kept in a local variable (`r = pthread_mutex_trylock(&q->mu); if (r == 0)`,
  also `bool ok = ... == 0` and `if ((r = ...) != 0)`) takes the lock where the call gave 0, and a later test of the
  variable (`!r`, `r == EBUSY`, `switch (r)`, a copy `int busy = r;`) goes the same way; a new value of the variable
  forgets it, and a release where the call failed shows the path from the call (`6:11 fails`). A whole number written
  to a local whose test guards a lock or a way out (`taken = true`) is a value the path knows, so a trylock spin with a
  blocking fallback passes; a local whose address is taken, a `volatile` and a `static` one never are. Run
  `--update-baseline` once after upgrading.
- A function walked again without its conditions, as its paths take more than 200 000 states, is listed in
  `incomplete_functions`.

Older versions (0.6.1 and before) are in the release notes: https://github.com/agentica-lang/cchecker/releases

[Unreleased]: https://github.com/agentica-lang/cchecker/compare/0.9.0...HEAD
[0.9.0]: https://github.com/agentica-lang/cchecker/compare/0.8.0...0.9.0
[0.8.0]: https://github.com/agentica-lang/cchecker/compare/0.7.0...0.8.0
[0.7.0]: https://github.com/agentica-lang/cchecker/compare/0.6.1...0.7.0
