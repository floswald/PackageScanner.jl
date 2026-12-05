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
`.mat` via `MAT`, `.pkl`/`.pickle` via `Pickle`, everything else via R's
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
n_duplicate_rows(data::AbstractDataFrame) = nrow(data) - nrow(unique(data))
