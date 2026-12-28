# Stage E: data plausibility / forensic-statistics audit (see plan10.md,
# issue #23). Ground-truth loading and per-column summary statistics,
# computed directly from the actual data file, for reconciliation against a
# paper's reported statistics (Stage C) elsewhere in this stage. Unlike
# Stage C/D, nothing here calls `claude -p` -- a fabrication flag must come
# from arithmetic, not a model's free-handed verdict (see crosscheck.jl's
# `compute_coverage` for the same principle).
#
# Deliberately a separate loader from `load_data_metadata` (data-loading.jl),
# not a change to it: that one caps rows for fast PII scanning and must keep
# doing so. This one always reads the whole file, for every format -- no
# size gate, since runtime is not a constraint for this check.

"""
    load_full_data(filepath::String)

Load a data file in full, with no row cap, for the ground-truth numeric
profiling that Stage E's plausibility checks need. Mirrors
`load_data_metadata`'s per-format dispatch (CSV via Julia's `CSV` package,
`.parquet` via `read_parquet`, `.mat` via `MAT`, `.pkl`/`.pickle` via
`Pickle`, everything else via R's
`haven`/`rio`), but passes no `n_max`/`limit` anywhere -- unlike
`load_data_metadata`, whose `.csv`/`.dta` branches cap at `max_rows` while
its `rio::import` branch already reads other formats whole. That
inconsistency is harmless for PII sampling but would make
`load_full_data`'s row counts and summary statistics format-dependent, so
it is not carried over here.

Returns the loaded table (a `DataFrame` or a `Dict`, depending on source
format), or `nothing` if the file cannot be loaded.
"""
function load_full_data(filepath::String)
    fname, ext = Base.Filesystem.splitext(filepath)
    ext = lowercase(ext)

    if ext == ".csv"
        return try
            CSV.read(filepath, DataFrame)
        catch e
            @warn "could not read CSV file $filepath: $e"
            nothing
        end
    elseif ext == ".parquet"
        return read_parquet(filepath)
    elseif ext == ".mat"
        return try
            matread(filepath)
        catch e
            @warn "could not read MAT file $filepath: $e"
            nothing
        end
    elseif ext == ".pkl" || ext == ".pickle"
        return try
            Pickle.load(filepath, proto = 5)
        catch e
            @warn "could not load pickle file $filepath: $e"
            nothing
        end
    else
        R"""
        is_dta <- tools::file_ext($filepath) == "dta"

        if (is_dta) {
            data = tryCatch(
                haven::read_dta($filepath),
                error = function(e){
                    message("Could not read file: ", $filepath)
                    return(NULL)
                }
            )
        } else {
            data <- tryCatch(
                rio::import($filepath),
                error = function(e) {
                    message("Could not read file: ", $filepath)
                    return(NULL)
                }
            )
        }
        """

        data = nothing
        try
            @rget data
        catch e
            @warn "conversion failed: $filepath: $e"
            data = nothing
        end
        return data
    end
end

"""
    column_summary_stats(data) -> Union{Dict,Nothing}

Ground-truth per-column summary statistics computed directly from a fully
loaded table (see `load_full_data`): for every column, `n_total` (row
count including missing), `n` (non-missing count), `n_unique` (distinct
non-missing values). For columns that are entirely numeric and non-missing
where present, also `mean`, `sd` (`missing` if fewer than 2 values), `min`,
`max` -- `missing` for non-numeric columns (e.g. strings, mixed types).

Works on `DataFrame`s and `Dict`s of vectors (the two shapes
`load_full_data` returns), matching `extract_metadata`'s dispatch in
data-loading.jl. Returns `nothing` for anything else, or for scalar-only
Dicts with no vector columns to summarize.
"""
function column_summary_stats(data)
    if data isa AbstractDataFrame
        cols = names(data)
        getcol = c -> data[!, c]
    elseif data isa AbstractDict
        cols = collect(keys(data))
        getcol = c -> data[c]
    else
        @warn "unsupported data type $(typeof(data)) for column summary stats"
        return nothing
    end

    stats = Dict{String,Dict{String,Any}}()
    for c in cols
        col = getcol(c)
        col isa AbstractVector || continue

        n_total = length(col)
        non_missing = filter(!ismissing, col)
        n_unique = length(unique(non_missing))

        if !isempty(non_missing) && all(x -> x isa Real, non_missing)
            stats[String(c)] = Dict{String,Any}(
                "n_total" => n_total,
                "n" => length(non_missing),
                "n_unique" => n_unique,
                "mean" => Statistics.mean(non_missing),
                "sd" => length(non_missing) > 1 ? Statistics.std(non_missing) : missing,
                "min" => minimum(non_missing),
                "max" => maximum(non_missing),
            )
        else
            stats[String(c)] = Dict{String,Any}(
                "n_total" => n_total,
                "n" => length(non_missing),
                "n_unique" => n_unique,
                "mean" => missing,
                "sd" => missing,
                "min" => missing,
                "max" => missing,
            )
        end
    end

    return isempty(stats) ? nothing : stats
end

"""
    n_duplicate_rows(data::AbstractDataFrame) -> Int

Count of fully-duplicated rows: `nrow(data) - nrow(unique(data))`. One of
the cheap Stage E fabrication signals (copy-pasted rows) -- meaningful only
on a fully loaded table (see `load_full_data`), since on a row-capped read
it would just count accidental duplicates within the truncated sample.
"""
n_duplicate_rows(data::AbstractDataFrame) = count_duplicate_rows(data)

"""
    count_duplicate_rows(data::AbstractDataFrame) -> Int

Number of rows that repeat an earlier row exactly (`isequal` in every
column): `nrow(data) - nrow(unique(data))`, computed by hashing each row
column by column and comparing only rows whose hashes collide.
`DataFrames.unique` takes tens of minutes on wide tables (1,000 x 2,000
ran past 15 minutes); this takes well under a second.
"""
function count_duplicate_rows(data::AbstractDataFrame)
    n = nrow(data)
    (n == 0 || ncol(data) == 0) && return 0
    h = zeros(UInt, n)
    for col in eachcol(data)
        h .= hash.(col, h)
    end
    groups = Dict{UInt,Vector{Int}}()
    for (i, x) in enumerate(h)
        push!(get!(groups, x, Int[]), i)
    end
    cols = collect(eachcol(data))
    same(i, j) = all(c -> isequal(c[i], c[j]), cols)
    dup = 0
    for idx in values(groups)
        length(idx) == 1 && continue
        distinct = Int[]
        for i in idx
            if any(j -> same(i, j), distinct)
                dup += 1
            else
                push!(distinct, i)
            end
        end
    end
    return dup
end

"""
    n_near_duplicate_rows(data::AbstractDataFrame; ignore_cols = String[])

Count of rows that become fully duplicated once `ignore_cols` are dropped --
the cheap fabrication pattern of copy-pasting a row and only changing an
id/index column. `ignore_cols` must be supplied explicitly (typically an id
or row-number column); this function does no column-role inference.
"""
function n_near_duplicate_rows(data::AbstractDataFrame; ignore_cols::Vector{String} = String[])
    keep = setdiff(names(data), ignore_cols)
    isempty(keep) && return 0
    return count_duplicate_rows(view(data, :, keep))
end

# --- GRIM/GRIMMER: internal consistency of reported-statistics text, no --
# data file needed at all. See claims_extraction.jl's CLAIMS_JSON_SCHEMA --
# `mean`/`sd` are extracted as strings specifically so the decimal places
# printed in the paper survive into these checks.

"""
    decimal_places(s::AbstractString) -> Int

Number of digits after the decimal point in `s` (e.g. `"6.830"` -> 3,
`"7"` -> 0). Used to recover the precision a paper reported a statistic to,
which plain `Float64` parsing would discard (`"6.830"` and `"6.83"` parse
to the same float but imply different GRIM checks).
"""
function decimal_places(s::AbstractString)
    dot = findfirst('.', s)
    isnothing(dot) && return 0
    return length(s) - dot
end

"""
    grim_consistent(mean_str::AbstractString, n::Integer) -> Union{Bool,Missing}

GRIM (granularity-related inconsistency of means) test: for a reported
`mean` (as printed, e.g. `"3.75"`) computed over `n` integer-granularity
observations (test scores, Likert items, counts -- NOT continuous
measures), check whether any integer sum `S` exists with
`round(S / n, digits = decimal_places(mean_str)) == mean`. If none does,
the reported mean cannot have come from `n` integer-valued observations,
independent of any data file -- this runs on Stage C's extracted
`descriptive_stats`/table `n` alone.

Returns `missing` if `n <= 0` or `mean_str` doesn't parse as a number.
"""
function grim_consistent(mean_str::AbstractString, n::Integer)
    n <= 0 && return missing
    reported = tryparse(Float64, mean_str)
    isnothing(reported) && return missing

    d = decimal_places(mean_str)
    candidate = reported * n
    tol = 10.0^(-d) / 2 + 1e-9
    for s in (floor(candidate), ceil(candidate))
        predicted = round(s / n, digits = d)
        isapprox(predicted, reported; atol = tol) && return true
    end
    return false
end

# --- Reported-vs-computed reconciliation (the core Stage E check) --

"""
    reconcile_n(claimed_n, actual_n; tol_frac = 0.02)

Compare a paper's claimed sample size against the actual row count computed
from the data file (see `column_summary_stats`). Returns `missing` if
either side is `missing`/`nothing`; otherwise a `NamedTuple` with
`claimed_n`, `actual_n`, `abs_diff`, `rel_diff`, and `match`
(`rel_diff <= tol_frac`). `tol_frac` is provisional -- see plan10.md's
calibration requirement before using this to auto-flag.
"""
function reconcile_n(claimed_n, actual_n; tol_frac::Real = 0.02)
    (ismissing(claimed_n) || isnothing(claimed_n) || ismissing(actual_n) || isnothing(actual_n)) && return missing
    diff = abs(claimed_n - actual_n)
    rel = actual_n == 0 ? (diff == 0 ? 0.0 : Inf) : diff / actual_n
    return (claimed_n = claimed_n, actual_n = actual_n, abs_diff = diff, rel_diff = rel, match = rel <= tol_frac)
end

"""
    reconcile_stat(claimed_str, computed; rel_tol = 0.05)

Compare a paper's reported statistic (as a string, e.g. from
`descriptive_stats`) against the value computed directly from the data file
(see `column_summary_stats`). Returns `missing` if `claimed_str` is
`missing`/`nothing`/unparseable or `computed` is `missing`; otherwise a
`NamedTuple` with `claimed`, `computed`, `abs_diff`, `rel_diff`, and `match`
(`rel_diff <= rel_tol`). `rel_tol` is provisional, pending calibration.
"""
function reconcile_stat(claimed_str, computed; rel_tol::Real = 0.05)
    (ismissing(claimed_str) || isnothing(claimed_str) || ismissing(computed)) && return missing
    claimed = tryparse(Float64, String(claimed_str))
    isnothing(claimed) && return missing

    diff = abs(claimed - computed)
    rel = computed == 0 ? (diff == 0 ? 0.0 : Inf) : diff / abs(computed)
    return (claimed = claimed, computed = computed, abs_diff = diff, rel_diff = rel, match = rel <= rel_tol)
end

"""
    reconcile_descriptive_stats(descriptive_stats::Vector, column_stats::Dict; rel_tol = 0.05)

For each Stage C `descriptive_stats` entry with `subgroup === nothing`
(full-sample rows only -- subgroup rows need a grouping column this
function does not attempt to infer, see plan10.md's v2 deferral), look up
a case-insensitively matching column in `column_stats` (from
`column_summary_stats`) by `variable` name, and reconcile `n`/`mean`/`sd`
against the ground truth. Entries with no matching column are reported as
`status = "no_matching_column"`, not silently dropped -- a paper-reported
variable with no corresponding data column is itself a finding.
"""
function reconcile_descriptive_stats(descriptive_stats::Vector, column_stats::Dict; rel_tol::Real = 0.05)
    results = Vector{Dict{String,Any}}()
    colnames_lower = Dict(lowercase(k) => k for k in keys(column_stats))

    for ds in descriptive_stats
        get(ds, "subgroup", nothing) !== nothing && continue

        varname = ds["variable"]
        match_key = get(colnames_lower, lowercase(varname), nothing)
        if isnothing(match_key)
            push!(results, Dict{String,Any}("variable" => varname, "status" => "no_matching_column"))
            continue
        end

        cs = column_stats[match_key]
        push!(results, Dict{String,Any}(
            "variable" => varname,
            "status" => "matched_column",
            "column" => match_key,
            "n" => reconcile_n(get(ds, "n", missing), get(cs, "n", missing)),
            "mean" => reconcile_stat(get(ds, "mean", missing), get(cs, "mean", missing); rel_tol = rel_tol),
            "sd" => reconcile_stat(get(ds, "sd", missing), get(cs, "sd", missing); rel_tol = rel_tol),
        ))
    end

    return results
end

# --- Terminal-digit / rounding-heap analysis --

"""
    terminal_digit_frequencies(values) -> Vector{Int}

Length-10 vector of counts of the last base-10 digit (`abs(round(Int, v)) % 10`)
across `values`, index `1` = digit `0` through index `10` = digit `9`.
Basis for `heaping_index`.
"""
function terminal_digit_frequencies(values)
    counts = zeros(Int, 10)
    for v in values
        # NaN, Inf and magnitudes beyond Int64 have no last digit to count
        (ismissing(v) || !(v isa Real) || !isfinite(v) || abs(v) >= 2.0^62) && continue
        d = abs(round(Int, v)) % 10
        counts[d + 1] += 1
    end
    return counts
end

"""
    heaping_index(values) -> Union{Float64,Missing}

Excess (or deficit) fraction of `values` whose last digit is `0` or `5`,
relative to the `0.2` expected under a uniform last digit. Positive means
over-heaping at round numbers (classic rounding-driven fabrication/recall
bias); negative means a suspicious *absence* of heaping -- e.g.
self-reported income that never rounds, which is its own red flag in the
opposite direction. Returns `missing` if `values` has no non-missing
entries.
"""
function heaping_index(values)
    counts = terminal_digit_frequencies(values)
    n = sum(counts)
    n == 0 && return missing
    return (counts[1] + counts[6]) / n - 0.2
end

# --- Goodness-of-fit-too-good test (the Levy-tweet case: not "non-normal", --
# but implausibly well-fit to normal) --

"""
    erf_approx(x::Float64) -> Float64

Abramowitz & Stegun 7.1.26 approximation to the error function (max error
~1.5e-7). No `SpecialFunctions.jl` dependency for a single approximation
used only internally here.
"""
function erf_approx(x::Float64)
    s = sign(x)
    x = abs(x)
    a1, a2, a3, a4, a5 = 0.254829592, -0.284496736, 1.421413741, -1.453152027, 1.061405429
    p = 0.3275911
    t = 1.0 / (1.0 + p * x)
    y = 1.0 - (((((a5 * t + a4) * t) + a3) * t + a2) * t + a1) * t * exp(-x * x)
    return s * y
end

"""
    standard_normal_cdf(z::Float64) -> Float64

`Φ(z)` via `erf_approx`.
"""
standard_normal_cdf(z::Float64) = 0.5 * (1.0 + erf_approx(z / sqrt(2.0)))

"""
    chi_square_cdf_approx(x::Float64, k::Int) -> Float64

Wilson-Hilferty approximation to the chi-square CDF with `k` degrees of
freedom: `P(X <= x)`. Used to locate `chi_square_gof_normal`'s statistic in
its null distribution without a `Distributions.jl` dependency.
"""
function chi_square_cdf_approx(x::Float64, k::Int)
    x <= 0 && return 0.0
    h = (x / k)^(1 / 3)
    mean_h = 1 - 2 / (9k)
    sd_h = sqrt(2 / (9k))
    z = (h - mean_h) / sd_h
    return standard_normal_cdf(z)
end

"""
    chi_square_gof_normal(values; nbins = 10, p_threshold = 0.01)

Chi-square goodness-of-fit test of `values` against a normal distribution
fit to their own sample mean/sd, using `nbins` equal-width bins spanning
`[min, max]`. Unlike a conventional GoF test (which flags *rejection* of
normality), this flags the opposite extreme: a statistic implausibly
*small* for its degrees of freedom, i.e. a fit too good to be the product
of genuine sampling variation -- the forensic signature in the motivating
case (an implausibly clean normal grade distribution), which a "reject
non-normality" test would never catch, since fabricated-smooth data IS
normal by construction.

Returns `missing` if there are fewer than 30 non-missing values, the sample
has zero variance, or any bin's expected count falls below 5 (the standard
chi-square rule of thumb -- with too few data points the test has no power
in either direction). Otherwise returns a `NamedTuple` with `statistic`,
`df`, `p_lower` (`P(X <= statistic)` under the null -- small `p_lower`
means an implausibly good fit), and `flag` (`p_lower < p_threshold`).

`nbins` and `p_threshold` are provisional defaults; plan10.md calls for
calibrating this specific check against already-cleared packages before
relying on `flag` for anything beyond a human pointer.
"""
function chi_square_gof_normal(values; nbins::Int = 10, p_threshold::Real = 0.01)
    vals = Float64[v for v in skipmissing(values) if v isa Real && isfinite(v)]
    n = length(vals)
    n < 30 && return missing

    mu = Statistics.mean(vals)
    sigma = Statistics.std(vals)
    sigma == 0 && return missing

    lo, hi = minimum(vals), maximum(vals)
    lo == hi && return missing
    edges = range(lo, hi; length = nbins + 1)

    observed = zeros(Int, nbins)
    for v in vals
        bin = clamp(searchsortedlast(edges, v), 1, nbins)
        observed[bin] += 1
    end

    expected = zeros(Float64, nbins)
    for i in 1:nbins
        plo = standard_normal_cdf((edges[i] - mu) / sigma)
        phi = standard_normal_cdf((edges[i + 1] - mu) / sigma)
        expected[i] = n * (phi - plo)
    end
    any(e -> e < 5, expected) && return missing

    statistic = sum((observed .- expected) .^ 2 ./ expected)
    df = nbins - 1 - 2  # two estimated params: mean, sd
    df < 1 && return missing

    p_lower = chi_square_cdf_approx(statistic, df)
    return (statistic = statistic, df = df, p_lower = p_lower, flag = p_lower < p_threshold)
end

# --- Synthetic-draw screen: uniform on round bounds (issue #23) --
#
# Seed-free: does not try to recover a generator or seed (that is rngdetect's
# job, JPE.jl#75). It looks for the shape a fabricator leaves when they type
# `runiform(.03, .085)` or `capital * runiform(.1, .2)`: a continuous
# variable (or a ratio of two) that is flat between two bounds with one or
# two significant digits. Real economic variables are almost never exactly
# uniform, and never exactly uniform between such bounds.
#
# Known blind spots (also printed in the report): draws applied to a subset of
# rows that no single column with few values identifies (`subset_draws` covers
# the others), normal or other non-uniform draws, sums of draws (Irwin-Hall),
# and per-unit values repeated across panel
# years (they fail the unique-share filter). Additive `k * X + U` is covered
# only for whole numbers (`rounded_additive_draws`).

const UNIFORM_MIN_N = 500           # fewer values: too little power, skip
const RATIO_SAMPLE_KURTOSIS_WINDOW = (-1.6, -0.7)  # wider than UNIFORM_KURTOSIS_WINDOW, for sampling error
const UNIFORM_MIN_UNIQUE_SHARE = 0.5  # drops ids, years, codes, panel-repeated values
const UNIFORM_MAX_KS = 2.0          # sqrt(n) * KS distance; null 1% point is ~1.63
const UNIFORM_MIN_KS = 0.2          # below: a deterministic grid (ranks, linspace), not draws
const BOUND_TOUCH_GAPS = 1e-3       # extreme this close to its bound (in range/n): scaled or ranked
const UNIFORM_KURTOSIS_WINDOW = (-1.35, -1.05)  # cheap prefilter; uniform is -1.2
const ROUND_MAX_SIG = 2             # bounds like .03, .085, 0.45, 10, 20
const ROUND_SLACK_GAPS = 8          # tolerance for extreme vs true bound, in range/n

const ADDITIVE_MIN_N = 200          # fewer rows: too little power, skip
const ADDITIVE_MAX_K = 5            # multipliers tried in a = k * b + draw
const ADDITIVE_MAX_WIDTH = 100      # widest draw range hi - lo considered
const ADDITIVE_MIN_PER_VALUE = 10   # rows needed per unit of width
const ADDITIVE_MIN_P = 0.01         # chi-square p below this: not a rounded uniform
const ADDITIVE_MIN_COR = 0.5        # a must follow b; else a is an index and b is noise
const ADDITIVE_MAX_Z = 3.3          # sqrt(n) * |cor(remainder, b)|: must look independent
const ADDITIVE_MIN_HALF_P = 0.001   # same fit, separately for low and high b
const PAIR_SAMPLE = 2_000           # rows of the first pass that rules out most column pairs
const ADDITIVE_SAMPLE_MIN_COR = 0.3 # looser than ADDITIVE_MIN_COR, for sampling error

const SUBSET_MAX_LEVELS = 12        # a column with more distinct values does not define subsets
const SUBSET_MAX_SHARE = 0.95       # larger subsets: as good as the whole file
const SUBSET_MAX_TESTED = 300       # largest subsets tested per file; the rest is reported
const SUBSET_MAX_BOUND_CHANCE = 1e-3  # chance of bounds this round by luck (`round_bounds_chance`)

"""
    excess_kurtosis(x::AbstractVector{<:Real}) -> Float64

Population excess kurtosis `m4 / m2^2 - 3`. `-1.2` for a uniform
distribution, `0` for a normal one. `NaN` for a constant vector.
"""
function excess_kurtosis(x::AbstractVector{<:Real})
    mu = Statistics.mean(x)
    m2 = Statistics.mean(v -> (v - mu)^2, x)
    m4 = Statistics.mean(v -> (v - mu)^4, x)
    return m4 / m2^2 - 3
end

"""
    round_bound(v, slack, side) -> Union{Tuple{Float64,Int},Nothing}

The value with the fewest significant digits (1 to 6) lying on the outer
side of `v` (`side = :lo`: at or below; `:hi`: at or above) and within
`slack` of it, returned as `(bound, significant_digits)`. `nothing` if no
such value exists with up to 6 digits. `0` counts as one digit.
"""
function round_bound(v::Real, slack::Real, side::Symbol)
    v == 0 && return (0.0, 1)
    for sig in 1:6
        q = exp10(floor(Int, log10(abs(v))) - sig + 1)
        r = side === :lo ? floor(v / q) * q : ceil(v / q) * q
        abs(r - v) <= slack && return (round(r; sigdigits = sig), sig)
    end
    return nothing
end

"""
    ks_uniform(sorted_u::AbstractVector{<:Real}) -> Float64

Kolmogorov-Smirnov distance between the sorted sample `sorted_u` (already
mapped to `[0, 1]`) and the standard uniform CDF.
"""
function ks_uniform(sorted_u::AbstractVector{<:Real})
    n = length(sorted_u)
    d = 0.0
    for (i, u) in enumerate(sorted_u)
        u = clamp(u, 0.0, 1.0)
        d = max(d, i / n - u, u - (i - 1) / n)
    end
    return d
end

"""
    uniform_on_round_bounds(values; min_n, max_ks, max_sig) -> Union{NamedTuple,Nothing}

Test whether `values` look like draws from `U(a, b)` with round `a`, `b`.
Missing and non-finite entries are dropped. Returns `nothing` when the
test does not apply: fewer than `min_n` values, fewer than
`UNIFORM_MIN_UNIQUE_SHARE` of them distinct (years, categorical codes,
per-unit values repeated across a panel), all values integer (row ids
`1:n`, which are exactly uniform on round bounds; `runiform` never yields
integers), a constant sample, or an excess
kurtosis outside `UNIFORM_KURTOSIS_WINDOW` (far from uniform -- a cheap
prefilter so the ratio screen stays fast).

Otherwise returns `(n, lo, hi, sig, ks, kurtosis, touches_bound, flag)`: `lo`/`hi` are
the roundest bounds within `ROUND_SLACK_GAPS * range / n` of the sample's
min/max (or the raw min/max if none is found), `sig` the larger of their
significant-digit counts, `ks` the `sqrt(n)`-scaled KS distance from
`U(lo, hi)`. `flag` requires `sig <= max_sig` and `ks < max_ks`:
flatness alone is not the signal, flatness between typed-in bounds is.
Two innocent look-alikes are excluded: values whose min or max sits on a
round bound (`touches_bound`: within `BOUND_TOUCH_GAPS * range / n`, which
a draw almost never does) are min-max scaled or rank-transformed, and a
fit too good for sampling (`ks <= UNIFORM_MIN_KS`) is a deterministic grid
such as `(i - 0.5) / n` percentile ranks.
"""
function uniform_on_round_bounds(
    values;
    min_n::Int = UNIFORM_MIN_N,
    max_ks::Real = UNIFORM_MAX_KS,
    max_sig::Int = ROUND_MAX_SIG,
)
    x = Float64[v for v in values if !ismissing(v) && v isa Real && isfinite(v)]
    n = length(x)
    n < min_n && return nothing
    lo, hi = extrema(x)
    hi > lo || return nothing
    k = excess_kurtosis(x)
    UNIFORM_KURTOSIS_WINDOW[1] <= k <= UNIFORM_KURTOSIS_WINDOW[2] || return nothing
    all(isinteger, x) && return nothing
    length(unique(x)) < UNIFORM_MIN_UNIQUE_SHARE * n && return nothing

    slack = ROUND_SLACK_GAPS * (hi - lo) / n
    rl = round_bound(lo, slack, :lo)
    rh = round_bound(hi, slack, :hi)
    blo, slo = isnothing(rl) ? (lo, 99) : rl
    bhi, shi = isnothing(rh) ? (hi, 99) : rh
    sig = max(slo, shi)

    sort!(x)
    ks = sqrt(n) * ks_uniform((x .- blo) ./ (bhi - blo))
    # draws never land on a bound; min-max scaled or rank-transformed values do
    touches = min(lo - blo, bhi - hi) < BOUND_TOUCH_GAPS * (hi - lo) / n
    return (n = n, lo = blo, hi = bhi, sig = sig, ks = ks, kurtosis = k, touches_bound = touches,
            flag = sig <= max_sig && UNIFORM_MIN_KS < ks < max_ks && !touches)
end

"""
    numeric_columns(data::AbstractDataFrame) -> Vector{Pair{String,Vector{Float64}}}

Every column whose non-missing entries are all `Real`, as a `Float64`
vector with `NaN` for missing -- the shape the uniform screens work on.
"""
function numeric_columns(data::AbstractDataFrame)
    out = Pair{String,Vector{Float64}}[]
    for c in names(data)
        col = data[!, c]
        nm = filter(!ismissing, col)
        (!isempty(nm) && all(v -> v isa Real, nm)) || continue
        push!(out, String(c) => Float64[ismissing(v) ? NaN : Float64(v) for v in col])
    end
    return out
end

"""
    uniform_columns(data::AbstractDataFrame; kwargs...) -> Dict{String,NamedTuple}

Test 1 of the synthetic-draw screen: every numeric column on which
`uniform_on_round_bounds` sets `flag`. `kwargs` are forwarded.
"""
function uniform_columns(data::AbstractDataFrame; kwargs...)
    out = Dict{String,NamedTuple}()
    for (c, v) in numeric_columns(data)
        r = uniform_on_round_bounds(v; kwargs...)
        !isnothing(r) && r.flag && (out[c] = r)
    end
    return out
end

"""
    uniform_ratios(data::AbstractDataFrame; skip = String[], alias_rtol = 1e-4, kwargs...)

Test 4 of the synthetic-draw screen: for every ordered pair `(a, b)` of
continuous numeric columns (see `uniform_on_round_bounds` for the
filters), test `a / b` on the rows where both are strictly positive --
the signature of `a = b * runiform(lo, hi)`.

Two deduplication rules keep the report readable:
- columns that are themselves flat (excess kurtosis inside
  `UNIFORM_KURTOSIS_WINDOW`: ids, cluster codes, draws test 1 already
  flagged) and columns in `skip` are not used: a flat column divided by a
  near-constant one is itself near-flat and adds nothing.
- pairs whose ratio vectors coincide (within `alias_rtol`, on the same
  rows) are one finding: the second is listed under `aliases`. This folds
  rescaled twins such as `x` and `x_book` (`x` deflated); `alias_rtol`
  allows for float32 storage.

Returns a vector of `Dict`s with `numerator`, `denominator`, `aliases`
(vector of `"a / b"` strings) and the `uniform_on_round_bounds` fields.
All pairs are tested, whatever the number of columns: `ratio_plausible`
rules out most of them on `PAIR_SAMPLE` evenly spaced rows.
"""
function uniform_ratios(
    data::AbstractDataFrame;
    skip::Vector{String} = String[],
    alias_rtol::Real = 1e-4,
    kwargs...,
)
    min_n = get(kwargs, :min_n, UNIFORM_MIN_N)
    cols = filter(numeric_columns(data)) do (c, v)
        c in skip && return false
        f = filter(isfinite, v)
        length(f) >= min_n || return false
        length(unique(f)) >= UNIFORM_MIN_UNIQUE_SHARE * length(f) || return false
        # a column that is itself flat (an id or cluster code, a flagged draw)
        # stays flat when divided by a near-constant one: skip it
        k = excess_kurtosis(f)
        !(UNIFORM_KURTOSIS_WINDOW[1] <= k <= UNIFORM_KURTOSIS_WINDOW[2])
    end

    samples = [pair_sample(v) for (_, v) in cols]

    hits = Dict{String,Any}[]
    ratio_vecs = Vector{Vector{Float64}}()
    for (i, (a, va)) in enumerate(cols), (j, (b, vb)) in enumerate(cols)
        (i == j || !ratio_plausible(va, vb, samples[i], samples[j], min_n)) && continue
        r = [(x > 0 && y > 0) ? x / y : NaN for (x, y) in zip(va, vb)]
        res = uniform_on_round_bounds(r; kwargs...)
        (isnothing(res) || !res.flag) && continue

        alias_of = findfirst(rv -> same_ratio(rv, r, alias_rtol), ratio_vecs)
        if !isnothing(alias_of)
            push!(hits[alias_of]["aliases"], "$a / $b")
            continue
        end
        push!(ratio_vecs, r)
        push!(hits, Dict{String,Any}(
            "numerator" => a, "denominator" => b, "aliases" => String[],
            "n" => res.n, "lo" => res.lo, "hi" => res.hi, "sig" => res.sig,
            "ks" => res.ks, "kurtosis" => res.kurtosis,
        ))
    end
    return hits
end

"""
    pair_sample(v) -> Vector

About `PAIR_SAMPLE` evenly spaced entries of `v` (all of them if it is
shorter), for the first pass over column pairs. Row-by-row draws look the
same on any subset of rows.
"""
pair_sample(v::Vector{Float64}) = v[1:max(1, length(v) ÷ PAIR_SAMPLE):end]

"""
    ratio_plausible(va, vb, sa, sb, min_n) -> Bool

Cheap passes of `uniform_ratios`: `false` if `va ./ vb` cannot qualify by its
kurtosis, first on the row samples `sa`, `sb` (only judged with at least
`UNIFORM_MIN_N` usable rows), then on all rows.
"""
function ratio_plausible(va::Vector{Float64}, vb::Vector{Float64}, sa::Vector{Float64}, sb::Vector{Float64}, min_n::Int)
    n, k = ratio_kurtosis(sa, sb)
    if n >= UNIFORM_MIN_N
        RATIO_SAMPLE_KURTOSIS_WINDOW[1] <= k <= RATIO_SAMPLE_KURTOSIS_WINDOW[2] || return false
    end
    n, k = ratio_kurtosis(va, vb)
    return n >= min_n && UNIFORM_KURTOSIS_WINDOW[1] <= k <= UNIFORM_KURTOSIS_WINDOW[2]
end

"""
    ratio_kurtosis(va, vb) -> Tuple{Int,Float64}

Number of rows where both values are positive (and the ratio finite), and the
excess kurtosis of `a / b` on them, without allocating.
"""
function ratio_kurtosis(va::Vector{Float64}, vb::Vector{Float64})
    n, s = 0, 0.0
    @inbounds @simd for i in eachindex(va, vb)
        r = va[i] / vb[i]
        ok = (va[i] > 0) & (vb[i] > 0) & isfinite(r)
        n += ok
        s += ifelse(ok, r, 0.0)
    end
    mu = s / n
    m2, m4 = 0.0, 0.0
    @inbounds @simd for i in eachindex(va, vb)
        r = va[i] / vb[i]
        ok = (va[i] > 0) & (vb[i] > 0) & isfinite(r)
        d2 = ifelse(ok, (r - mu)^2, 0.0)
        m2 += d2
        m4 += d2^2
    end
    return n, n * m4 / m2^2 - 3
end

"""
    row_subsets(data::AbstractDataFrame) -> Vector{NamedTuple}

Row subsets `column == level` for every column with at most
`SUBSET_MAX_LEVELS` distinct non-missing values, as `(column, level, n)`,
largest first. Only subsets of at least `UNIFORM_MIN_N` rows and at most
`SUBSET_MAX_SHARE` of the file; identical subsets (a dummy and the category
it encodes) are listed once.
"""
function row_subsets(data::AbstractDataFrame)
    out = NamedTuple{(:column, :level, :n),Tuple{String,Any,Int}}[]
    seen = Set{Tuple{Int,UInt}}()
    for c in names(data)
        for (level, id) in level_rows(data[!, c])
            UNIFORM_MIN_N <= id[1] <= SUBSET_MAX_SHARE * nrow(data) || continue
            id in seen && continue
            push!(seen, id)
            push!(out, (column = c, level = level, n = id[1]))
        end
    end
    return sort!(out; by = s -> -s.n)
end

"Rows per level of `col` as `level => (count, fingerprint of the row numbers)`; empty with too many levels."
function level_rows(col::AbstractVector)
    levels = Dict{nonmissingtype(eltype(col)),Tuple{Int,UInt}}()
    for (i, v) in enumerate(col)
        ismissing(v) && continue
        n, h = get(levels, v, (0, UInt(0)))
        n == 0 && length(levels) == SUBSET_MAX_LEVELS && return empty!(levels)
        levels[v] = (n + 1, h + hash(i))
    end
    return levels
end

"""
    subset_draws(data::AbstractDataFrame; columns = String[], ratios = Dict{String,Any}[]) -> NamedTuple

The tests of `uniform_columns` and `uniform_ratios` on each subset of
`row_subsets`: finds `replace a = b * runiform(lo, hi) if treated == 0`,
which over the whole file is a mixture and not flat.

`columns` and `ratios` are the findings on the whole file (names, and the
output of `uniform_ratios`). They are not repeated, and neither is a ratio
that on the subset is a constant multiple of one of them (a deflated copy
within one year). Columns or ratios the subset was cut from are dropped
(`is_bin`): any smooth variable is nearly flat within a narrow bin.

Far more tests are run here than on the whole file, on fewer rows, so the
bounds must also be too round to be luck (`round_bounds_chance` at most
`SUBSET_MAX_BOUND_CHANCE`). Short subsets with bounds such as 0.18 and 0.66
cannot pass.

Returns `(hits, n_subsets, n_tested)`. A hit is a `Dict` with `column`, or
`numerator` and `denominator`, the `uniform_on_round_bounds` fields, the
largest subset it was found in (`subset`), the `other_subsets`, and
`aliases` as in `uniform_ratios`.
"""
function subset_draws(data::AbstractDataFrame; columns = String[], ratios = Dict{String,Any}[])
    subsets = row_subsets(data)
    tested = first(subsets, SUBSET_MAX_TESTED)
    hits = Dict{String,Any}[]
    isempty(tested) && return (hits = hits, n_subsets = 0, n_tested = 0)

    numeric = numeric_columns(data)
    values = Dict(numeric)
    cols = filter(((c, v),) -> !(c in columns) && count(isfinite, v) >= UNIFORM_MIN_N, numeric)
    known = [(values[h["numerator"]], values[h["denominator"]]) for h in ratios]
    flat(k) = UNIFORM_KURTOSIS_WINDOW[1] <= k <= UNIFORM_KURTOSIS_WINDOW[2]
    maybe_flat(k) = RATIO_SAMPLE_KURTOSIS_WINDOW[1] <= k <= RATIO_SAMPLE_KURTOSIS_WINDOW[2]
    is_hit(res) = !isnothing(res) && res.flag && round_bounds_chance(res) <= SUBSET_MAX_BOUND_CHANCE
    # flat over the whole file (ids, codes): not used in ratios, as in `uniform_ratios`
    flat_overall = Set(c for (c, v) in cols if flat(excess_kurtosis(filter(isfinite, v))))

    for s in tested
        rows = findall(isequal(s.level), data[!, s.column])
        sampled = rows[1:max(1, length(rows) ÷ PAIR_SAMPLE):end]
        label = "$(s.column) = $(s.level)"

        eligible = Tuple{String,Vector{Float64},Vector{Float64}}[]   # name, all rows, sampled rows of the subset
        for (c, v) in cols
            count(i -> isfinite(v[i]), rows) >= UNIFORM_MIN_N || continue
            sv = v[sampled]
            f = filter(isfinite, sv)
            length(f) < UNIFORM_MIN_N && (f = filter(isfinite, v[rows]))
            length(unique(f)) >= UNIFORM_MIN_UNIQUE_SHARE * length(f) || continue
            k = excess_kurtosis(f)
            if maybe_flat(k)
                res = uniform_on_round_bounds(view(v, rows))
                if is_hit(res) && !is_bin(v, rows)
                    add_subset_hit!(hits, Dict{String,Any}("column" => c), res, label)
                end
            end
            (flat(k) || c in flat_overall) || push!(eligible, (c, v, sv))
        end

        found = Vector{Float64}[]     # ratios reported for this subset
        found_hits = Dict{String,Any}[]
        for (i, (a, va, sa)) in enumerate(eligible), (j, (b, vb, sb)) in enumerate(eligible)
            i == j && continue
            n, k = ratio_kurtosis(sa, sb)
            n >= UNIFORM_MIN_N && !maybe_flat(k) && continue
            r = [positive_ratio(va[q], vb[q]) for q in rows]
            res = uniform_on_round_bounds(r)
            is_hit(res) || continue
            any(((x, y),) -> proportional(r, [positive_ratio(x[q], y[q]) for q in rows]), known) && continue
            twin = findfirst(f -> proportional(r, f), found)
            if !isnothing(twin)
                alias = "$a / $b"
                h = found_hits[twin]
                (alias in h["aliases"] || alias == "$(h["numerator"]) / $(h["denominator"])") || push!(h["aliases"], alias)
                continue
            end
            is_bin(positive_ratio.(va, vb), rows) && continue
            h = add_subset_hit!(hits, Dict{String,Any}("numerator" => a, "denominator" => b), res, label)
            push!(found, r)
            push!(found_hits, h)
        end
    end
    return (hits = hits, n_subsets = length(subsets), n_tested = length(tested))
end

positive_ratio(x::Float64, y::Float64) = (x > 0 && y > 0) ? x / y : NaN

"""
    round_bounds_chance(res) -> Float64

Rough chance that a sample with arbitrary bounds would match bounds as round
as `res.lo` and `res.hi`: for each, the tolerance used to find it relative to
the spacing of numbers with as few digits. Small for `U(0.1, 0.15)` on 5,000
rows, near 1 for `U(0.18, 0.66)` on 500. A bound within the tolerance of 0
counts as 0. The spacing is the one on the sample's side of the bound: 0.1,
not 1, for an upper bound of 1.
"""
function round_bounds_chance(res::NamedTuple)
    slack = ROUND_SLACK_GAPS * (res.hi - res.lo) / res.n
    return prod(((res.lo, nextfloat(res.lo)), (res.hi, prevfloat(res.hi)))) do (b, inside)
        abs(b) <= slack && return ROUND_SLACK_GAPS / res.n
        sig = findfirst(s -> round(b; sigdigits = s) == b, 1:6)
        isnothing(sig) && return 1.0
        return min(1.0, slack / exp10(floor(Int, log10(abs(inside))) - sig + 1))
    end
end

"""
Add the finding `what` (its column names) in the subset `label` to `hits`, or
only the label if it was found in a larger subset before. Returns the hit.
"""
function add_subset_hit!(hits::Vector{Dict{String,Any}}, what::Dict{String,Any}, res::NamedTuple, label::String)
    is_same(h) = all(k -> get(h, k, nothing) == get(what, k, nothing), ("column", "numerator", "denominator")) ||
                 (haskey(what, "numerator") && "$(what["numerator"]) / $(what["denominator"])" in h["aliases"])
    i = findfirst(is_same, hits)
    if !isnothing(i)
        push!(hits[i]["other_subsets"], label)
        return hits[i]
    end
    push!(hits, merge(what, Dict{String,Any}(
        "subset" => label, "other_subsets" => String[], "aliases" => String[],
        "n" => res.n, "lo" => res.lo, "hi" => res.hi, "sig" => res.sig,
        "ks" => res.ks, "kurtosis" => res.kurtosis,
    )))
    return hits[end]
end

"""
    proportional(r, ref; rtol = 1e-3) -> Bool

Whether `r` is a constant multiple of `ref` on the rows where both are
finite, which must be at least 90% of the finite rows of `r`.
"""
function proportional(r::Vector{Float64}, ref::Vector{Float64}; rtol::Real = 1e-3)
    n, both, scale = 0, 0, NaN
    for (x, y) in zip(r, ref)
        isfinite(x) || continue
        n += 1
        isfinite(y) || continue
        both += 1
        q = x / y
        isnan(scale) && (scale = q)
        abs(q / scale - 1) <= rtol || return false
    end
    return both >= 0.9 * n && both > 0
end

"""
    is_bin(v, rows) -> Bool

Whether `rows` looks like a bin cut from `v` itself: no value of the other
rows lies inside the range `v` has on `rows`, and the nearest one is close
(5% of the range) to it. Separate draws per group leave a gap or overlap.
"""
function is_bin(v::Vector{Float64}, rows::Vector{Int})
    lo, hi = extrema(q -> isfinite(v[q]) ? v[q] : NaN, Iterators.filter(q -> isfinite(v[q]), rows))
    inside = falses(length(v))
    inside[rows] .= true
    nearest = Inf
    for (i, x) in enumerate(v)
        (inside[i] || !isfinite(x)) && continue
        lo < x < hi && return false
        nearest = min(nearest, x <= lo ? lo - x : x - hi)
    end
    return nearest <= 0.05 * (hi - lo)
end

"""
    rounded_uniform_p(counts::AbstractVector{<:Integer}) -> Float64

Chi-square p-value of `counts` (one entry per integer from `lo` to `hi`)
against `round(U(lo, hi))`: every interior integer equally likely, the two
end values half as likely, because only half an interval rounds to them.
"""
function rounded_uniform_p(counts::AbstractVector{<:Integer})
    width = length(counts) - 1
    e = sum(counts) / width
    stat = sum(enumerate(counts)) do (i, o)
        ei = (i == 1 || i == width + 1) ? e / 2 : e
        (o - ei)^2 / ei
    end
    return 1 - chi_square_cdf_approx(Float64(stat), width)
end

"""
    rounded_additive_draws(data::AbstractDataFrame)

Additive part of the synthetic-draw screen: whole-number columns `a`, `b`
with `a = k * b + round(U(lo, hi))`, the signature of
`gen a = k * b + round(runiform(lo, hi))`, for `k` in `1:ADDITIVE_MAX_K`.

The remainder `a - k * b` must
- take few values (`hi - lo` between 2 and `ADDITIVE_MAX_WIDTH`, with at least
  `ADDITIVE_MIN_PER_VALUE` rows per unit of width),
- fit `round(U(lo, hi))` (`rounded_uniform_p`), also separately for the rows
  with `b` below and above its mean: a draw does not depend on `b`, while a
  few survey answers repeated over many rows can fit by accident overall, and
- be uncorrelated with `b`, while `a` itself follows `b`
  (`ADDITIVE_MIN_COR`). Without this, a year or group index minus any small
  count would flag, as an index is itself evenly spread.

Rows where either value is missing are dropped; `ADDITIVE_MIN_N` must remain.
For `k = 1` only the ordering with the mostly positive remainder is
considered (`a = b + U` and `b = a - U` are the same finding). If several
`k` qualify, the one whose remainder is least correlated with `b` is kept.

All pairs of columns are tested, whatever their number: `additive_plausible`
rules out most of them on `PAIR_SAMPLE` evenly spaced rows.

Returns a vector of `Dict`s with `column`, `base`, `k`, `lo`, `hi`, `n`, `p`.
"""
function rounded_additive_draws(data::AbstractDataFrame)
    cols = filter(numeric_columns(data)) do (_, v)
        f = filter(isfinite, v)
        length(f) >= ADDITIVE_MIN_N && all(isinteger, f) && !allequal(f)
    end
    samples = [pair_sample(v) for (_, v) in cols]

    # a sum with a draw of width >= 2 spans at least 2: a 0/1 dummy cannot be `a`
    wide = [maximum(x -> isnan(x) ? -Inf : x, v) - minimum(x -> isnan(x) ? Inf : x, v) >= 2 for (_, v) in cols]

    hits = Dict{String,Any}[]
    for (i, (a, va)) in enumerate(cols), (j, (b, vb)) in enumerate(cols)
        (i == j || !wide[i] || !additive_plausible(samples[i], samples[j])) && continue
        best, best_cor = nothing, Inf
        follows = nothing   # whether a follows b: computed once, only if some k gets that far
        for k in 1:ADDITIVE_MAX_K
            span = remainder_range(va, vb, k)
            isnothing(span) && continue
            isnothing(follows) && (follows = pair_cor(va, vb) >= ADDITIVE_MIN_COR)
            follows || break
            res = rounded_additive_fit(va, vb, k, span...)
            (isnothing(res) || res.cor >= best_cor) && continue
            best, best_cor = res, res.cor
        end
        isnothing(best) && continue
        push!(hits, Dict{String,Any}("column" => a, "base" => b, "k" => best.k, "lo" => best.lo,
                                     "hi" => best.hi, "n" => best.n, "p" => best.p))
    end
    return hits
end

"""
    additive_plausible(sa, sb) -> Bool

First pass of `rounded_additive_draws` on a sample of rows: `false` if the
pair cannot qualify. For every `k` the remainder already spans more than
`ADDITIVE_MAX_WIDTH` (then it does in the full column too), or `a` does not
follow `b` even loosely. The correlation is only used with at least
`ADDITIVE_MIN_N` complete rows in the sample.
"""
function additive_plausible(sa::Vector{Float64}, sb::Vector{Float64})
    any(k -> !isnothing(finite_range(sa, sb, k)), 1:ADDITIVE_MAX_K) || return false
    n = count(((x, y),) -> isfinite(x) && isfinite(y), zip(sa, sb))
    return n < ADDITIVE_MIN_N || !(pair_cor(sa, sb) < ADDITIVE_SAMPLE_MIN_COR)
end

"""
    finite_range(va, vb, k) -> Union{Tuple{Int,Float64,Float64},Nothing}

`(n, lo, hi)` of the finite values of `a - k * b`, or `nothing` as soon as
they span more than `ADDITIVE_MAX_WIDTH`.
"""
function finite_range(va::Vector{Float64}, vb::Vector{Float64}, k::Int)
    n, lo, hi = 0, Inf, -Inf
    for (x, y) in zip(va, vb)
        r = x - k * y
        isfinite(r) || continue
        n += 1
        lo, hi = min(lo, r), max(hi, r)
        hi - lo > ADDITIVE_MAX_WIDTH && return nothing   # almost every pair stops here
    end
    return (n, lo, hi)
end

"""
    pair_cor(va, vb; k = 0) -> Float64

Correlation of `a - k * b` with `b` over the rows where both are finite,
without allocating.
"""
function pair_cor(va::Vector{Float64}, vb::Vector{Float64}; k::Int = 0)
    n, mr, mb, srr, sbb, srb = 0, 0.0, 0.0, 0.0, 0.0, 0.0
    for (x, y) in zip(va, vb)
        r = x - k * y
        (isfinite(r) && isfinite(y)) || continue
        n += 1
        dr, db = r - mr, y - mb
        mr += dr / n
        mb += db / n
        srr += dr * (r - mr)
        sbb += db * (y - mb)
        srb += dr * (y - mb)
    end
    return srb / sqrt(srr * sbb)
end

"""
    remainder_range(va, vb, k) -> Union{Tuple{Int,Int,Int},Nothing}

`(n, lo, hi)` of the remainder `a - k * b` (`NaN` marks missing), or
`nothing` if it cannot be a draw `rounded_additive_draws` looks for: too few
rows, or a range too narrow or too wide.
"""
function remainder_range(va::Vector{Float64}, vb::Vector{Float64}, k::Int)
    span = finite_range(va, vb, k)
    isnothing(span) && return nothing
    n, lo, hi = span
    n >= ADDITIVE_MIN_N || return nothing
    width = hi - lo
    (width >= 2 && n >= ADDITIVE_MIN_PER_VALUE * width) || return nothing
    k == 1 && lo + hi < 0 && return nothing
    return (n, Int(lo), Int(hi))
end

"""
    rounded_additive_fit(va, vb, k, n, lo, hi) -> Union{NamedTuple,Nothing}

Whether the remainder `a - k * b`, with `(n, lo, hi)` from
`remainder_range`, fits `round(U(lo, hi))` and is uncorrelated with `b`.
Returns `(k, lo, hi, n, p, cor)`, `cor` being `|cor(a - k * b, b)|`, or
`nothing`.
"""
function rounded_additive_fit(va::Vector{Float64}, vb::Vector{Float64}, k::Int, n::Int, lo::Int, hi::Int)
    mean_b = sum(y for (x, y) in zip(va, vb) if isfinite(x) && isfinite(y)) / n
    low, high = zeros(Int, hi - lo + 1), zeros(Int, hi - lo + 1)
    for (x, y) in zip(va, vb)
        r = x - k * y
        isfinite(r) && ((y <= mean_b ? low : high)[Int(r - lo) + 1] += 1)
    end
    for half in (low, high)
        # half the rows per value the whole needs; smaller groups are not judged
        2 * sum(half) >= ADDITIVE_MIN_PER_VALUE * (hi - lo) || continue
        rounded_uniform_p(half) >= ADDITIVE_MIN_HALF_P || return nothing
    end
    counts = low .+ high
    p = rounded_uniform_p(counts)
    p >= ADDITIVE_MIN_P || return nothing

    c = abs(pair_cor(va, vb; k = k))
    c * sqrt(n) < ADDITIVE_MAX_Z || return nothing
    return (k = k, lo = lo, hi = hi, n = n, p = p, cor = c)
end

"""
    same_ratio(r1, r2, rtol) -> Bool

Whether two ratio vectors are defined on the same rows and agree there
within relative tolerance `rtol`.
"""
function same_ratio(r1::Vector{Float64}, r2::Vector{Float64}, rtol::Real)
    for (x, y) in zip(r1, r2)
        isfinite(x) == isfinite(y) || return false
        isfinite(x) && !isapprox(x, y; rtol = rtol) && return false
    end
    return true
end

"""
    reconcile_table_ns(tables::Vector, file_row_counts::Dict{String,Int}; tol_frac = 0.02)

For each Stage C table spec with a non-`nothing` `n`, find the data file in
`file_row_counts` (filepath => actual row count, from `load_full_data`
+ `nrow`) whose row count is closest to the claimed `n`, and reconcile
against it via `reconcile_n`. There is no Stage A/D-style file link used
here -- deliberately the simplest thing that works without inventing an
unfounded table-to-file mapping: closest match, reported as such, not
asserted as the correct file. Tables with `n === nothing` are skipped, not
reported as a mismatch (nothing claimed, nothing to check).
"""
function reconcile_table_ns(tables::Vector, file_row_counts::Dict{String,Int}; tol_frac::Real = 0.02)
    results = Vector{Dict{String,Any}}()
    isempty(file_row_counts) && return results

    for t in tables
        claimed_n = get(t, "n", nothing)
        isnothing(claimed_n) && continue

        best_file, best_rec = nothing, nothing
        for (f, actual_n) in file_row_counts
            rec = reconcile_n(claimed_n, actual_n; tol_frac = tol_frac)
            ismissing(rec) && continue
            if isnothing(best_rec) || rec.rel_diff < best_rec.rel_diff
                best_file, best_rec = f, rec
            end
        end

        push!(results, Dict{String,Any}(
            "table" => get(t, "label", "?"),
            "closest_file" => best_file,
            "reconciliation" => best_rec,
        ))
    end

    return results
end

"""
    data_plausibility_audit(datafiles::Vector{String}, fp::String; claims = nothing, ignore_cols = String[],
                            relative_to = nothing, skipped = Dict{String,String}())

Stage E entry point. For each file in `datafiles`: load in full
(`load_full_data`), compute ground-truth `column_summary_stats`, exact and
near-duplicate row counts, and per-numeric-column `heaping_index` /
`chi_square_gof_normal`. If `claims` (Stage C's parsed `structured_output`,
with `descriptive_stats` and per-table `n`) is given, also reconcile
reported statistics against these computed ones via
`reconcile_descriptive_stats` and `reconcile_table_ns`. Writes
`report-data-plausibility.md` into `fp` (which must already exist) and
returns the per-file results as a `Dict`.

Files that fail to load (see `load_full_data`) are recorded with
`status = "load_failed"` and otherwise skipped, not silently dropped.
`ignore_cols` is forwarded to `n_near_duplicate_rows` for every file alike
(e.g. a common id-column name) -- per-file column selection is not
supported here.

`relative_to`: when given, results (and the report) are keyed by each
file's path relative to it, not by the absolute path. `skipped`: files the
caller chose not to load, mapped to the reason; each is listed in the
report with that reason as its status.
"""
function data_plausibility_audit(
    datafiles::Vector{String},
    fp::String;
    claims = nothing,
    ignore_cols::Vector{String} = String[],
    relative_to::Union{Nothing,String} = nothing,
    skipped::AbstractDict{String,String} = Dict{String,String}(),
)
    isdir(fp) || error("execute `classify_files()` first")

    file_results = Dict{String,Dict{String,Any}}()
    file_row_counts = Dict{String,Int}()
    all_column_stats = Dict{String,Dict{String,Any}}()

    for (f, reason) in skipped
        file_results[isnothing(relative_to) ? f : relpath(f, relative_to)] = Dict("status" => reason)
    end

    for (i, df) in enumerate(datafiles)
        key = isnothing(relative_to) ? df : relpath(df, relative_to)
        # One line per file before loading: a file that hangs is named in the log.
        @info "Stage E: file $i/$(length(datafiles)), $(round(filesize(df) / 1e6, digits = 1)) MB: $key"
        data = load_full_data(df)
        if isnothing(data)
            file_results[key] = Dict("status" => "load_failed")
            continue
        end

        cs = column_summary_stats(data)
        if isnothing(cs)
            file_results[key] = Dict("status" => "no_summarizable_columns")
            continue
        end

        result = Dict{String,Any}("status" => "ok", "column_stats" => cs)

        if data isa AbstractDataFrame
            result["n_rows"] = nrow(data)
            result["n_duplicate_rows"] = n_duplicate_rows(data)
            result["n_near_duplicate_rows"] = n_near_duplicate_rows(data; ignore_cols = ignore_cols)
            file_row_counts[key] = nrow(data)

            heaping = Dict{String,Any}()
            gof = Dict{String,Any}()
            for (col, stats) in cs
                stats["mean"] === missing && continue
                heaping[col] = heaping_index(data[!, col])
                gof[col] = chi_square_gof_normal(data[!, col])
            end
            result["heaping"] = heaping
            result["gof"] = gof

            ucols = uniform_columns(data)
            result["uniform_columns"] = ucols
            result["uniform_ratios"] = uniform_ratios(data; skip = collect(keys(ucols)))
            result["additive_draws"] = rounded_additive_draws(data)
            sub = subset_draws(data; columns = collect(keys(ucols)), ratios = result["uniform_ratios"])
            result["subset_draws"] = sub.hits
            result["n_subsets"], result["n_subsets_tested"] = sub.n_subsets, sub.n_tested
        end

        for (col, stats) in cs
            all_column_stats[col] = stats
        end

        file_results[key] = result
    end

    descriptive_reconciliation = Vector{Dict{String,Any}}()
    table_reconciliation = Vector{Dict{String,Any}}()
    if !isnothing(claims)
        descriptive_reconciliation =
            reconcile_descriptive_stats(get(claims, "descriptive_stats", []), all_column_stats)
        table_reconciliation = reconcile_table_ns(get(claims, "tables", []), file_row_counts)
    end

    report = render_data_plausibility_report(file_results, descriptive_reconciliation, table_reconciliation)
    open(joinpath(fp, "report-data-plausibility.md"), "w") do io
        write(io, report)
    end

    return file_results
end

"""
    render_data_plausibility_report(file_results, descriptive_reconciliation, table_reconciliation)

Render `report-data-plausibility.md`: a mandatory caveats block (matching
`crosscheck.jl`/`data_dependency_audit.jl`'s pattern -- every flag below is
a pointer for human review, never a determination), per-file row/duplicate
counts, reported-vs-computed N and descriptive-stat reconciliation (when
Stage C claims were supplied), and per-column heaping/goodness-of-fit
flags.
"""
function render_data_plausibility_report(
    file_results::Dict,
    descriptive_reconciliation::Vector,
    table_reconciliation::Vector,
)
    io = IOBuffer()
    println(io, "### Data Plausibility / Forensic-Statistics Audit\n")
    println(io, "_Generated on $(Dates.now())_\n")
    println(io, """
    **Caveats (read before using this report):**
    - **Every flag below is a pointer for human review, never a fabrication
      determination.** Each check below has an innocent explanation as well as
      a suspicious one; use judgment, do not auto-reject on this report alone.
    - **Thresholds are provisional, not yet calibrated** against a sample of
      already-cleared packages (see plan10.md/issue #23). Treat borderline
      flags especially cautiously until that calibration is done.
    - **N reconciliation uses a closest-row-count match across all data files**,
      not a verified file-to-table link -- a "match" here is suggestive, not
      proof the regression actually used that file.
    - **The goodness-of-fit-too-good check needs >=30 non-missing values and
      non-degenerate bins** to run at all; `missing` below means "not checkable
      with this much data," not "passed."
    """)

    println(io, "#### Per-File Summary\n")
    println(io, "| Data file | Rows | Exact duplicates | Near-duplicates |")
    println(io, "|-----------|------|-------------------|-------------------|")
    for (f, r) in sort(collect(file_results); by = first)
        if get(r, "status", "") != "ok"
            println(io, "| `$f` | - | - | $(r["status"]) |")
            continue
        end
        println(io, "| `$f` | $(get(r, "n_rows", "-")) | $(get(r, "n_duplicate_rows", "-")) | $(get(r, "n_near_duplicate_rows", "-")) |")
    end
    println(io)

    println(io, "#### Reported-vs-Computed N (per table)\n")
    if isempty(table_reconciliation)
        println(io, "No table-level `n` to reconcile (either no claims supplied, or no table reported `n`).\n")
    else
        println(io, "| Table | Claimed N | Closest file | Actual N | Rel. diff | Match |")
        println(io, "|-------|-----------|--------------|----------|-----------|-------|")
        for t in table_reconciliation
            rec = t["reconciliation"]
            if isnothing(rec)
                println(io, "| $(t["table"]) | - | - | - | - | no comparable file |")
            else
                println(io, "| $(t["table"]) | $(rec.claimed_n) | `$(t["closest_file"])` | $(rec.actual_n) | $(round(rec.rel_diff * 100, digits = 1))% | $(rec.match ? "✅" : "⚠️") |")
            end
        end
        println(io)
    end

    println(io, "#### Reported-vs-Computed Descriptive Statistics\n")
    if isempty(descriptive_reconciliation)
        println(io, "No descriptive statistics to reconcile (either no claims supplied, or the paper reported none).\n")
    else
        println(io, "| Variable | Status | N match | Mean match | SD match |")
        println(io, "|----------|--------|---------|------------|----------|")
        for d in descriptive_reconciliation
            if d["status"] == "no_matching_column"
                println(io, "| $(d["variable"]) | ⚠️ no matching data column | - | - | - |")
                continue
            end
            n_ok = ismissing(d["n"]) ? "-" : (d["n"].match ? "✅" : "⚠️ ($(round(d["n"].rel_diff * 100, digits = 1))%)")
            mean_ok = ismissing(d["mean"]) ? "-" : (d["mean"].match ? "✅" : "⚠️ ($(round(d["mean"].rel_diff * 100, digits = 1))%)")
            sd_ok = ismissing(d["sd"]) ? "-" : (d["sd"].match ? "✅" : "⚠️ ($(round(d["sd"].rel_diff * 100, digits = 1))%)")
            println(io, "| $(d["variable"]) | matched `$(d["column"])` | $n_ok | $mean_ok | $sd_ok |")
        end
        println(io)
    end

    println(io, "#### Terminal-Digit Heaping and Goodness-of-Fit Flags\n")
    any_flags = false
    for (f, r) in sort(collect(file_results); by = first)
        get(r, "status", "") == "ok" || continue
        for (col, h) in get(r, "heaping", Dict())
            ismissing(h) && continue
            if abs(h) > 0.1
                any_flags = true
                direction = h > 0 ? "over-heaping at 0/5" : "suspiciously little heaping"
                println(io, "- `$f` column `$col`: $direction (excess = $(round(h, digits = 3)))")
            end
        end
        for (col, g) in get(r, "gof", Dict())
            ismissing(g) && continue
            if g.flag
                any_flags = true
                println(io, "- `$f` column `$col`: implausibly good fit to normal (p_lower = $(round(g.p_lower, digits = 4)), df = $(g.df))")
            end
        end
    end
    any_flags || println(io, "None found.")
    println(io)

    render_uniform_section(io, file_results)

    return String(take!(io))
end

"""
    render_uniform_section(io, file_results)

The synthetic-draw part of `report-data-plausibility.md`: columns and
column ratios uniform between round bounds (`uniform_columns`,
`uniform_ratios`), also within subsets of rows (`subset_draws`), and
whole-number columns equal to another column plus a
rounded uniform draw (`rounded_additive_draws`), with the screen's blind
spots stated so that "none found" is not read as "no random draws".
"""
function render_uniform_section(io::IO, file_results::Dict)
    println(io, "#### Synthetic-Draw Signatures (uniform between round bounds)\n")
    println(io, """
    A real variable is rarely flat between two bounds typed with one or two
    significant digits; `runiform(.03, .085)` or `capital * runiform(.1, .2)`
    is. The same goes for a whole-number column that equals a multiple of
    another column plus an evenly spread remainder, as
    `2 * x + round(runiform(0, 10))` gives.
    Each hit below is consistent with such a draw. It is not proof: ask
    the authors how the variable was built. Declared, legitimate draws stored
    in the data (treatment assignment, tie-breaks, simulation inputs) flag
    too: check the README before raising it. Columns and ratios are also
    tested within each group of rows that share one value of a column with at
    most $SUBSET_MAX_LEVELS values (treated or not, year). This screen does **not** catch
    draws applied to any other subset of rows, normal or other non-uniform draws,
    sums of draws, additive noise in columns that are not whole numbers, or
    per-unit values repeated across panel years. Columns with fewer than
    $UNIFORM_MIN_N values ($ADDITIVE_MIN_N for the additive test) are not tested.
    """)
    fmt(x) = string(round(x; sigdigits = 4))
    any_hit = false
    for (f, r) in sort(collect(file_results); by = first)
        get(r, "status", "") == "ok" || continue
        for (col, u) in sort(collect(get(r, "uniform_columns", Dict())); by = first)
            any_hit = true
            println(io, "- `$f` column `$col` ~ U($(fmt(u.lo)), $(fmt(u.hi))) " *
                        "(n = $(u.n), √n·KS = $(round(u.ks, digits = 2)), excess kurtosis = $(round(u.kurtosis, digits = 3)))")
        end
        for h in get(r, "uniform_ratios", [])
            any_hit = true
            alias = isempty(h["aliases"]) ? "" : "; same ratio as " * join(("`$a`" for a in h["aliases"]), ", ")
            println(io, "- `$f` ratio `$(h["numerator"]) / $(h["denominator"])` ~ U($(fmt(h["lo"])), $(fmt(h["hi"]))) " *
                        "(n = $(h["n"]), √n·KS = $(round(h["ks"], digits = 2))$alias)")
        end
        for h in get(r, "subset_draws", [])
            any_hit = true
            what = haskey(h, "column") ? "column `$(h["column"])`" : "ratio `$(h["numerator"]) / $(h["denominator"])`"
            alias = isempty(h["aliases"]) ? "" : "; same up to scale: " * join(("`$a`" for a in h["aliases"]), ", ")
            others = h["other_subsets"]
            also = isempty(others) ? "" : "; also where " * join(("`$o`" for o in first(others, 5)), ", ") *
                                          (length(others) > 5 ? " and $(length(others) - 5) more" : "")
            println(io, "- `$f` $what, only where `$(h["subset"])`, ~ U($(fmt(h["lo"])), $(fmt(h["hi"]))) " *
                        "(n = $(h["n"]), √n·KS = $(round(h["ks"], digits = 2))$alias$also)")
        end
        if get(r, "n_subsets", 0) > get(r, "n_subsets_tested", 0)
            println(io, "- `$f`: only the $(r["n_subsets_tested"]) largest of $(r["n_subsets"]) row subsets were tested")
        end
        for h in get(r, "additive_draws", [])
            any_hit = true
            mult = h["k"] == 1 ? "" : "$(h["k"]) × "
            println(io, "- `$f` column `$(h["column"])` = $mult`$(h["base"])` + round(U($(h["lo"]), $(h["hi"]))) " *
                        "(n = $(h["n"]), fit p = $(round(h["p"], digits = 2)))")
        end
    end
    any_hit || println(io, "None found.")
    return nothing
end

"""
Extensions `run_data_plausibility` loads: the tabular formats among
`classify_files`' data extensions. Archives, spatial files, JSON and
binary Julia formats are left out.
"""
const STAGE_E_EXTENSIONS = (".dta", ".csv", ".xlsx", ".xls", ".ods", ".rds", ".rda", ".rdata",
                            ".sav", ".sas7bdat", ".mat", ".parquet", ".pkl", ".pickle")

"""
    stage_e_datafiles(pkg_loc; no_data_scan = ["__MACOSX", "renv"], max_file_gb = Inf)
        -> (files::Vector{String}, skipped::Dict{String,String})

The tabular data files under `pkg_loc` (see `STAGE_E_EXTENSIONS`), sorted.
Paths containing any `no_data_scan` entry are dropped, as in
`precheck_package`, and so are macOS `._` resource forks. Files larger than
`max_file_gb` are not returned but listed in `skipped` with the reason, so
the report can say they were not checked.
"""
function stage_e_datafiles(pkg_loc::String; no_data_scan = ["__MACOSX", "renv"], max_file_gb::Real = Inf)
    files = String[]
    skipped = Dict{String,String}()
    for (root, _, fs) in walkdir(pkg_loc), f in fs
        startswith(f, "._") && continue
        any(e -> endswith(lowercase(f), e), STAGE_E_EXTENSIONS) || continue
        path = joinpath(root, f)
        any(pat -> occursin(pat, path), no_data_scan) && continue
        gb = filesize(path) / 1e9
        if gb > max_file_gb
            skipped[path] = "skipped: $(round(gb, digits = 2)) GB, above the $(max_file_gb) GB limit"
        else
            push!(files, path)
        end
    end
    return sort(files), skipped
end

"""
    run_data_plausibility(pkg_loc, out; claims_path = nothing, no_data_scan = ["__MACOSX", "renv"],
                          max_file_gb = Inf) -> Dict

Run Stage E on a whole unpacked package: pick its tabular data files
(`stage_e_datafiles`), read Stage C's `claims.json` at `claims_path` if it
exists, and call `data_plausibility_audit` with paths relative to
`pkg_loc`. Writes `report-data-plausibility.md` into `out` (created if
missing) and returns the per-file results.

The report holds screening flags for the data editor. It is not meant for
authors: the caller must keep it out of anything sent to them.
"""
function run_data_plausibility(pkg_loc::String, out::String;
                               claims_path::Union{Nothing,String} = nothing,
                               no_data_scan = ["__MACOSX", "renv"],
                               max_file_gb::Real = Inf)
    mkpath(out)
    files, skipped = stage_e_datafiles(pkg_loc; no_data_scan = no_data_scan, max_file_gb = max_file_gb)
    claims = nothing
    if !isnothing(claims_path) && isfile(claims_path)
        claims = try
            JSON.parsefile(claims_path)
        catch e
            @warn "Stage E: could not parse $claims_path, reported-vs-computed checks skipped: $e"
            nothing
        end
    end
    @info "Stage E: $(length(files)) tabular data file(s), $(length(skipped)) skipped by size"
    return data_plausibility_audit(files, out; claims = claims, relative_to = pkg_loc, skipped = skipped)
end
