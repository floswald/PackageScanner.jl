# Random-number calls in data-construction code (issue #35, item 2).
#
# A data file filled with simulated values usually comes from a script that
# both draws random numbers and saves a data file. Deterministic: find the
# code files that WRITE a data file of the package (`data_lineage` writers)
# and list their random-number calls. Estimation scripts that bootstrap and
# save results also match; findings are leads for the data editor, graded
# against the README's imputation/simulation statement (see
# `rng_construction_severity`), never a verdict.

"""
    RNG_PATTERNS

Random-number calls per language, keyed by the symbol `code_language` returns.
Deliberately excludes resampling commands (`bsample`, R `sample()`) and
generic method names (`rng.normal`) that would flood the report.
"""
const RNG_PATTERNS = Dict(
    :stata => [r"\bset\s+seed\b", r"\bruniform(int)?\s*\(", r"\buniform\s*\(\s*\)", r"\brnormal\s*\(",
               r"\brbinomial\s*\(", r"\brpoisson\s*\(", r"\brgamma\s*\(", r"\brbeta\s*\(",
               r"\brexponential\s*\(", r"\brchi2\s*\(", r"\brt\s*\(", r"\bdrawnorm\b"],
    :r => [r"\bset\.seed\s*\(", r"\br(unif|norm|binom|pois|gamma|beta|exp|lnorm|t|chisq)\s*\("],
    :python => [r"\b(np|numpy)\.random\.", r"\brandom\.(seed|random|uniform|gauss|normalvariate|randint)\s*\(",
                r"\bdefault_rng\s*\("],
    :julia => [r"\bRandom\.seed!\s*\(", r"\brandn?\s*\(", r"\b(MersenneTwister|Xoshiro)\s*\("],
    :matlab => [r"\brng\s*\(", r"\brand[ni]?\s*\("],
)

const RNG_LANGUAGE_BY_EXT = Dict(
    ".do" => :stata, ".ado" => :stata,
    ".r" => :r, ".rmd" => :r, ".qmd" => :r,
    ".py" => :python, ".ipynb" => :python,
    ".jl" => :julia, ".jmd" => :julia,
    ".m" => :matlab,
)

"""
    code_language(path) -> Union{Symbol,Nothing}

Language of a code file for `RNG_PATTERNS`, from its extension; `nothing` if
not covered.
"""
code_language(path::AbstractString) = get(RNG_LANGUAGE_BY_EXT, lowercase(splitext(path)[2]), nothing)

"""
    strip_comment(line, lang) -> String

The code part of `line`: whole-line comments become "", trailing comments are
cut (`//` in Stata, `#` in R/Python/Julia, `%` in MATLAB). A comment marker
inside a string literal also cuts; acceptable for a lead.
"""
function strip_comment(line::AbstractString, lang::Symbol)
    s = strip(line)
    if lang == :stata
        startswith(s, "*") && return ""
        return first(split(s, "//"))
    elseif lang == :matlab
        return first(split(s, "%"))
    else
        return first(split(s, "#"))
    end
end

"""
    rng_calls(codefile) -> Vector{NamedTuple{(:line, :code)}}

Lines of `codefile` with a random-number call (comments ignored). Empty for
languages not in `RNG_PATTERNS` or unreadable files.
"""
function rng_calls(codefile::AbstractString)
    lang = code_language(codefile)
    out = NamedTuple{(:line, :code), Tuple{Int, String}}[]
    isnothing(lang) && return out
    lines = try
        readlines(codefile)
    catch e
        @warn "could not read code file $codefile: $e"
        return out
    end
    in_block = false  # Stata /* ... */
    for (n, raw) in enumerate(lines)
        line = raw
        if lang == :stata
            if in_block
                occursin("*/", line) || continue
                line = last(split(line, "*/"; limit = 2)); in_block = false
            end
            line = replace(line, r"/\*.*?\*/" => "")
            if occursin("/*", line)
                line = first(split(line, "/*")); in_block = true
            end
        end
        code = strip_comment(line, lang)
        any(p -> occursin(p, code), RNG_PATTERNS[lang]) && push!(out, (line = n, code = strip(raw)))
    end
    return out
end

"""
    rng_in_construction(lineage, pkg_root) -> Vector{Dict}

For every code file that writes an INTERMEDIATE data file in `lineage` (from
`data_lineage`: one that another code file reads) and contains random-number
calls: `script` and `writes` (those intermediates, relative to `pkg_root`) and
`calls` (`line`, `code`). Sorted by script. Files a script writes that no
other script reads are outputs (bootstrap draws, estimates, simulated
moments), not data construction, and are ignored.
"""
function rng_in_construction(lineage::AbstractDict, pkg_root::AbstractString)
    writes = Dict{String, Vector{String}}()
    for (df, rw) in lineage, cf in rw.writers
        any(!=(cf), rw.readers) || continue
        push!(get!(writes, cf, String[]), relpath(df, pkg_root))
    end
    out = Dict{String, Any}[]
    for cf in sort(collect(keys(writes)))
        calls = rng_calls(cf)
        isempty(calls) && continue
        push!(out, Dict("script" => relpath(cf, pkg_root), "writes" => sort(writes[cf]),
                        "calls" => [Dict("line" => c.line, "code" => c.code) for c in calls]))
    end
    return out
end

"""
    scan_rng_construction(pkg_dir) -> Vector{Dict}

`rng_in_construction` for the package at `pkg_dir`: classifies its code and
data files (manifests go to a scratch folder) and builds the lineage map.
"""
function scan_rng_construction(pkg_dir::AbstractString)
    manifests = mktempdir()
    try
        codefiles = classify_files(String(pkg_dir), "code", manifests)
        datafiles = classify_files(String(pkg_dir), "data", manifests)
        refs = data_dependency_audit(datafiles, codefiles, manifests)
        return rng_in_construction(data_lineage(datafiles, codefiles; references = refs), pkg_dir)
    finally
        rm(manifests; recursive = true, force = true)
    end
end

"""
    rng_construction_severity(result) -> String

"OK" when no script that builds an intermediate data file draws random
numbers (or the field is missing or `nothing`). "High" only on a
contradiction: such draws, and a README stating that no values are imputed or
simulated (`imputation_statement.status == "present_none"`). "Medium"
otherwise (README silent, or it discloses some simulated values): a lead to
check, since simulation-based estimation also builds intermediates from draws.
"""
function rng_construction_severity(result::AbstractDict)
    f = get(result, "rng_in_construction", nothing)
    (isnothing(f) || isempty(f)) && return "OK"
    imp = get(result, "imputation_statement", nothing)
    contradiction = imp isa AbstractDict && imp["status"] == "present_none"
    return contradiction ? "High" : "Medium"
end
