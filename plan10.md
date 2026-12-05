# Plan: Issue #TBD — Stage E: Data Plausibility / Forensic-Statistics Audit

## Motivation

Prompted by a live case on X ([@LevyAntoine](https://x.com/LevyAntoine/status/2128927751449264216)):
a high-profile paper whose replication package reproduces cleanly but whose
underlying data looks fabricated (an implausibly normal grade distribution).
Stages A-D (data dependency, README structure, claims extraction, crosscheck)
all check *reproducibility* — does the code/data story hang together. None of
them check whether the data itself is internally plausible. This plan scopes
that missing check as a new Stage E.

**Design decision:** compute everything arithmetically in Julia, never via a
`claude -p` call. Stage C/D already establish this split (LLM extracts
structured claims from the paper; Julia scores them deterministically, see
`compute_coverage` in `crosscheck.jl`) and a fabrication flag is the last
thing that should come from a model free-handing a verdict.

**Design decision:** no size gate. Runtime is not a constraint for this check
(a 24h preprocess is acceptable) — simplifies the loader work considerably.

## Core check: reported-vs-computed summary statistics

The highest-yield check is not a forensic proxy (Benford, heaping) but a
direct comparison: does the paper's reported summary-statistics table match
summary stats computed from the actual data file? Forensic proxies infer
plausibility from the reported numbers alone; this checks the reported
numbers against ground truth, which is strictly more powerful whenever the
data file is actually present in the package (the common case).

## v1 scope, ordered by yield

1. **`load_full_data(filepath)`** — new loader alongside `load_data_metadata`
   in `data-loading.jl`. Always reads the whole file for every format (fixes
   today's inconsistency where `.csv`/`.dta` cap at 1000 rows via
   `limit`/`n_max` but `rio::import` does not). Separate function, not a
   change to `load_data_metadata` — PII scanning deliberately wants the cheap
   capped read and must not regress.
2. **Column summary-stats computation** — for every column of a loaded table:
   n (non-missing), mean, sd, min, max, n unique, n duplicate rows. Ground
   truth that everything else compares against.
3. **`CLAIMS_JSON_SCHEMA` extension** (Stage C) — add reported `n`, `mean`,
   `sd`, min/max, and subgroup Ns per table/variable. Currently unextracted;
   needed as the "reported" half of every reconciliation below.
4. **Reported-vs-computed reconciliation** (the core new check) — does the
   paper's claimed N match the actual row count (overall and per subgroup)?
   Does reported mean/SD fall within a stated tolerance of computed mean/SD
   for the column Stage A/D already linked to that claim? Large unexplained
   mismatches are the headline flag. Reuses Stage A's data-file-to-code-file
   links and Stage D's claim-to-evidence matching pattern rather than
   duplicating that plumbing.
5. **GRIM/GRIMMER on reported statistics** — no data file needed: given a
   reported mean to *d* decimals + N on an integer-granularity measure (test
   scores, Likert items, counts), check whether `mean × N` is consistent with
   an integer sum. Catches internal inconsistency in the paper even when no
   matching data file exists at all. Cheapest test in scope; can ship
   independent of items 1-2.
6. **Duplicate / near-duplicate row detection** — trivial once the full table
   is loaded (item 1-2); catches copy-paste fabrication.
7. **Terminal-digit / rounding-heap analysis** — flag both directions:
   over-heaping at round numbers *and* a suspicious absence of expected
   heaping (e.g. self-reported income with zero rounding at all).
8. **Goodness-of-fit-too-good test** (the grade-distribution case from the
   tweet) — flag a KS/chi-square statistic implausibly low in its own null
   distribution, NOT "non-normal". Real grade data has integer bins,
   ceiling/floor effects, pass-threshold bunching; a naive "flag non-normal"
   check fires on every honest dataset and misses the fabricated one. Needs
   calibration (see below) before thresholds are fixed — most misfire-prone
   item in scope.

## Deferred to v2 (behind calibration)

- **Benford's law** — weak precondition fit for grades/shares/ages/Likert
  data; will fire constantly on honest packages.
- **Variance-uniformity-across-subgroups** — needs an automatically
  identified grouping column; depends on Stage C extracting a subgroup
  definition first.

## Non-negotiable: calibration + report framing

- Run every threshold (items 4, 7, 8 especially) against a sample of
  already-cleared packages before fixing it; target an explicit, stated
  false-positive rate. No threshold chosen a priori.
- Output report (`report-data-plausibility.md`) must open with a mandatory
  caveats block, matching the pattern already used in `crosscheck.jl` and
  `data_dependency_audit.jl`: every flag is "a human must look at this,"
  never a determination, and should name the innocent explanation that would
  also produce it.

## Process

Per `CLAUDE.md`: new branch, one unit test per check, incremental commits,
PR via `gh`.
