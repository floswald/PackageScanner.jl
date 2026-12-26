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

Calls that draw random values, per language, keyed by the symbol
`code_language` returns. Deliberately excludes resampling and shuffling
(`bsample`, R `sample()`, `random.choice`, `randperm`) and generic method
names (`rng.normal`; its `default_rng(` is matched instead) that would flood
the report. Seeding is in `RNG_SEED_PATTERNS`.
"""
const RNG_PATTERNS = Dict(
    :stata => [r"\buniform\s*\(\s*\)", r"\bdrawnorm\b",
               r"\br(uniform(int)?|normal|binomial|nbinomial|poisson|gamma|igaussian|beta|exponential|chi2|t|weibull(ph)?|logistic|laplace|cauchy|hypergeometric)\s*\("],
    :r => [r"\br(unif|norm|binom|nbinom|pois|gamma|beta|exp|lnorm|t|chisq|f|logis|weibull|cauchy|geom|hyper|multinom|mvnorm|truncnorm)\s*\(",
           r"\bmvrnorm\s*\("],
    :python => [r"\b(np|numpy)\.random\.(?!(seed|set_state|choice|shuffle|permutation)\b)",
                r"\brandom\.(random|uniform|gauss|normal|normalvariate|lognormvariate|expovariate|betavariate|gammavariate|triangular|randint|randrange|randn|rand)\s*\(",
                r"\bdefault_rng\s*\("],
    :julia => [r"\brandn?\s*\("],
    :matlab => [r"\brand[ni]?\s*\(", r"\b(norm|unif|unid|exp|poiss|bino|gam|beta|logn|wbl|mvn)rnd\s*\("],
)

"""
    RNG_SEED_PATTERNS

Calls that only set the state of a generator. Listed next to a script's draws
as context, but not a draw by themselves.
"""
const RNG_SEED_PATTERNS = Dict(
    :stata => [r"\bset\s+seed\b"],
    :r => [r"\bset\.seed\s*\("],
    :python => [r"\brandom\.seed\s*\("],
    :julia => [r"\bRandom\.seed!\s*\(", r"\b(MersenneTwister|Xoshiro)\s*\("],
    :matlab => [r"\brng\s*\("],
)

# Names that do not draw values when imported from Python's random modules
const PY_RANDOM_NOT_DRAWS = ("seed", "set_state", "choice", "choices", "shuffle", "sample", "permutation")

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

The code part of `line`: cut at the first `%` in MATLAB, `#` in the other
languages. A comment marker inside a string literal also cuts; acceptable for
a lead. Stata needs `strip_stata_comments`.
"""
strip_comment(line::AbstractString, lang::Symbol) = first(split(strip(line), lang == :matlab ? "%" : "#"))

"""
    strip_stata_comments(line, in_block) -> (code::String, in_block::Bool)

The code part of a Stata `line`, and whether a `/* ... */` block is still open
after it. `*` lines and `//` comments are cut first and quoted strings are
skipped over, so the `/*` of a path such as `"raw/*.csv"` or
`// reads raw/*.csv` does not open a block. `//` starts a comment only at the
start of a line or after a blank, as in Stata. Text in quotes is kept: it may
be code stored in a macro.
"""
function strip_stata_comments(line::AbstractString, in_block::Bool)
    !in_block && startswith(lstrip(line), "*") && return "", false
    code = IOBuffer()
    in_string, prev = false, ' '
    chars = collect(line)
    i = 1
    while i <= length(chars)
        c = chars[i]
        next = i < length(chars) ? chars[i + 1] : ' '
        if in_block
            c == '*' && next == '/' && (in_block = false; i += 1)
            i += 1
            continue
        end
        if !in_string && c == '/' && next == '*'
            in_block = true
            i += 2
            continue
        end
        !in_string && c == '/' && next == '/' && isspace(prev) && break
        c == '"' && (in_string = !in_string)
        print(code, c)
        prev = c
        i += 1
    end
    return String(take!(code)), in_block
end

"""
    python_imported_draws(lines) -> Union{Regex,Nothing}

Pattern for calls to functions a Python file imports by name from `random` or
`numpy.random` (`from random import uniform as u` gives `u(`), or `nothing`.
Only names on the `import` line itself are seen.
"""
function python_imported_draws(lines)
    names = String[]
    for line in lines
        m = match(r"\bfrom\s+(?:numpy\.)?random\s+import\s+([\w\s,()]+)", strip_comment(line, :python))
        isnothing(m) && continue
        for item in split(m[1], ',')
            words = split(strip(item, ['(', ')', ' ', '\t']))
            (isempty(words) || first(words) in PY_RANDOM_NOT_DRAWS) && continue
            push!(names, last(words))
        end
    end
    isempty(names) && return nothing
    return Regex("(?<![\\w.])(" * join(unique(names), "|") * ")\\s*\\(")
end

"""
    rng_calls(codefile) -> Vector{NamedTuple{(:line, :code, :draw)}}

Lines of `codefile` that draw random numbers (`draw = true`) or only set a
seed (`draw = false`), comments ignored. Empty for languages not in
`RNG_PATTERNS` or unreadable files.
"""
function rng_calls(codefile::AbstractString)
    lang = code_language(codefile)
    out = NamedTuple{(:line, :code, :draw), Tuple{Int, String, Bool}}[]
    isnothing(lang) && return out
    lines = try
        readlines(codefile)
    catch e
        @warn "could not read code file $codefile: $e"
        return out
    end
    patterns = RNG_PATTERNS[lang]
    if lang == :python
        imported = python_imported_draws(lines)
        isnothing(imported) || (patterns = [patterns; imported])
    end
    in_block = false  # Stata /* ... */
    for (n, raw) in enumerate(lines)
        if lang == :stata
            code, in_block = strip_stata_comments(raw, in_block)
        else
            code = strip_comment(raw, lang)
        end
        draw = any(p -> occursin(p, code), patterns)
        (draw || any(p -> occursin(p, code), RNG_SEED_PATTERNS[lang])) &&
            push!(out, (line = n, code = strip(raw), draw = draw))
    end
    return out
end

"""
    rng_in_construction(lineage, pkg_root) -> Vector{Dict}

For every code file that writes an INTERMEDIATE data file in `lineage` (from
`data_lineage`: one that another code file reads) and draws random numbers: `script` and `writes` (those intermediates, relative to `pkg_root`) and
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
        any(c -> c.draw, calls) || continue   # a seed alone draws nothing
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
numbers, or the field is missing (a result from before this check existed).
"Medium" if the field is `nothing`: the scan failed, so nothing was checked.
Otherwise "High" only on a
contradiction: such draws, and a README stating that no values are imputed or
simulated (`imputation_statement.status == "present_none"`). "Medium"
otherwise (README silent, or it discloses some simulated values): a lead to
check, since simulation-based estimation also builds intermediates from draws.
"""
function rng_construction_severity(result::AbstractDict)
    f = get(result, "rng_in_construction", [])
    isnothing(f) && return "Medium"
    isempty(f) && return "OK"
    imp = get(result, "imputation_statement", nothing)
    contradiction = imp isa AbstractDict && imp["status"] == "present_none"
    return contradiction ? "High" : "Medium"
end
