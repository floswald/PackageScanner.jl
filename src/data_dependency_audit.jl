# Data Dependency Audit Module
#
# Cross-references data files present in a replication package against the code
# files, to determine which code file(s) (if any) reference each data file.
#
# This is deliberately language-agnostic: instead of parsing per-language loader
# syntax (`read_csv`, `haven::read_dta`, `pd.read_stata`, ...), it reverse-indexes
# each data file's name as a plain-text token against every code file. Any
# language that loads a local file passes its name as a string literal somewhere,
# so this covers all languages present in the package without enumerating loader
# function names.

"""
    is_word_char(c::Char)

A character that can be part of an identifier/filename token (letters, digits, underscore).
Used to check word-boundaries around a matched filename token, so that e.g. a short
stem like `"data"` does not match inside an unrelated longer word.
"""
is_word_char(c::Char) = isletter(c) || isdigit(c) || c == '_'

"""
    token_occurs(token::AbstractString, text::AbstractString)

Check whether `token` occurs in `text` as a whole, word-bounded match (not merely
as a substring of a longer token). Dots and other non-word characters in `token`
(as in a filename like `survey.dta`) are matched literally.
"""
function token_occurs(token::AbstractString, text::AbstractString)
    isempty(token) && return false
    start = firstindex(text)
    while true
        rng = findnext(token, text, start)
        isnothing(rng) && return false
        i, j = first(rng), last(rng)
        before_ok = i == firstindex(text) || !is_word_char(text[prevind(text, i)])
        after_ok = j == lastindex(text) || !is_word_char(text[nextind(text, j)])
        before_ok && after_ok && return true
        start = nextind(text, i)
    end
end

"""
    data_file_tokens(datafile::AbstractString; min_stem_length = 3)

Candidate search tokens for a data file: its basename (with extension) always,
and its filename stem (without extension) only if at least `min_stem_length`
characters long, to avoid false positives from very short stems.
"""
function data_file_tokens(datafile::AbstractString; min_stem_length::Int = 3)
    fname = basename(datafile)
    stem, _ = splitext(fname)
    tokens = [fname]
    if length(stem) >= min_stem_length && stem != fname
        push!(tokens, stem)
    end
    return tokens
end

"""
    data_dependency_audit(datafiles::Array, codefiles::Array, fp::String; min_stem_length = 3)

For each file in `datafiles`, search every file in `codefiles` for a word-bounded
occurrence of that data file's basename or stem. Writes `report-data-dependencies.md`
into `fp`.

# Arguments
- `datafiles`: paths to data files, as returned by `classify_files(pkg_loc, "data", fp)`
- `codefiles`: paths to code files, as returned by `classify_files(pkg_loc, "code", fp)`
- `fp`: output folder path (must already exist, i.e. `classify_files` ran first)
- `min_stem_length`: minimum stem length to use as a search token (default 3)

# Returns
`Dict{String, Vector{String}}` mapping each data file to the list of code files
that reference it. An empty vector means the data file is an orphan: present in
the package but no code reference to it was found.

# Known limitations
Static string matching cannot catch filenames built dynamically at runtime
(e.g. `paste0(dir, year, ".csv")`, glob loops, `file.path(...)`), nor files
fetched from a URL rather than loaded from a local path already in the package.
"""
function data_dependency_audit(datafiles::Array, codefiles::Array, fp::String; min_stem_length::Int = 3)
    isdir(fp) || error("execute `classify_files()` first")

    output_file = joinpath(fp, "report-data-dependencies.md")

    # Read each code file once
    code_contents = Dict{String, String}()
    for cf in codefiles
        code_contents[cf] = try
            read(cf, String)
        catch e
            @warn "could not read code file $cf: $e"
            ""
        end
    end

    references = Dict{String, Vector{String}}()

    for df in datafiles
        tokens = data_file_tokens(df; min_stem_length = min_stem_length)
        hits = String[]
        for (cf, content) in code_contents
            if any(t -> token_occurs(t, content), tokens)
                push!(hits, cf)
            end
        end
        references[df] = sort(hits)
    end

    n_total = length(references)
    orphans = [df for (df, hits) in references if isempty(hits)]
    n_orphans = length(orphans)

    splitat = basename(dirname(fp))

    open(output_file, "w") do io
        println(io, "### Data Dependency Audit\n")
        println(io, "_Generated on $(Dates.now())_\n")
        println(io,
        """
        **Warning**: this audit is a static string search (data file name as a word-bounded
        token in the code text), not a trace of actual data loading. It cannot catch filenames
        built dynamically at runtime, or data fetched from a URL rather than a local path. Treat
        it as a lead for manual review, not as ground truth.

        """)
        println(io, "| Data files | Referenced by code | Orphans (no code reference found) |")
        println(io, "|------------|---------------------|-------------------------------------|")
        println(io, "| $n_total | $(n_total - n_orphans) | $n_orphans |\n")

        println(io, "#### Detail\n")
        for df in sort(collect(keys(references)))
            hits = references[df]
            println(io, "**$(path_splitter(df, splitat))**\n")
            if isempty(hits)
                println(io, "- ⚠️ ORPHAN: no code reference found")
            else
                for cf in hits
                    println(io, "- referenced by `$(path_splitter(cf, splitat))`")
                end
            end
            println(io)
        end
    end

    return references
end

# ── Data lineage: read vs. write ────────────────────────────────────────────
#
# `data_dependency_audit` only says "this code file mentions this data file".
# For the raw-data provenance stage (see provenance.jl) we need direction:
# which code *produces* a data file, and which only *consumes* it. Data files
# no code produces are the package's pipeline roots -- what the authors treat
# as raw input -- and each root must be either genuinely raw (cited, or
# generated by documented collection) or else evidence that the pipeline
# starts downstream of preprocessing that isn't in the package.
#
# Same language-agnostic, line-level token approach as above: a line that
# mentions the data file is a *write* if it also matches one of
# `DATA_WRITE_PATTERNS`, else a *read*. Static and approximate by design (a
# filename held in a variable defined on another line is classified by the
# line that names it, usually the assignment, i.e. as a read); the LLM stage
# downstream is told to treat this map as a lead, not ground truth.

"""
    DATA_WRITE_PATTERNS

Regexes (case-insensitive) that mark a code line as *writing* a data file, per
language: Stata, R, Python, Julia, MATLAB. A line mentioning a data file and
matching any of these counts as a write; any other mention counts as a read.
"""
const DATA_WRITE_PATTERNS = [
    # Stata (and MATLAB `save`)
    r"^\s*(?:qui(?:etly)?\s*:?\s*)?(?:save|saveold)\b"i,
    r"\bexport\s+(?:delimited|excel)\b"i,
    r"\boutsheet\b"i,
    r"\bsaving\s*\("i,
    # R
    r"\bsaveRDS\s*\("i,
    r"\bsave\s*\("i,
    r"\bwrite\.(?:csv2?|table|dta|xlsx?)\s*\("i,
    r"\bwrite_(?:csv|tsv|delim|dta|sav|rds|parquet|feather|xlsx|fst)\s*\("i,
    r"\bfwrite\s*\("i,
    r"\bwrite_fst\s*\("i,
    # Python
    r"\.to_(?:csv|parquet|stata|pickle|excel|feather|json|hdf|sql)\s*\("i,
    r"\bpickle\.dump\s*\("i,
    r"\bnp\.save[z]?(?:_compressed)?\s*\("i,
    r"\bnp\.savetxt\s*\("i,
    # Julia
    r"\b(?:CSV|Arrow|XLSX|JLD2|Parquet2?)\.write(?:table)?\s*\("i,
    r"\bjldsave\s*\("i,
    r"@save\b"i,
    r"\bserialize\s*\("i,
    # MATLAB
    r"\b(?:writetable|writematrix|writecell|csvwrite|dlmwrite|xlswrite)\s*\("i,
]

"""
    is_write_line(line::AbstractString) -> Bool

Whether `line` matches any of `DATA_WRITE_PATTERNS`.
"""
is_write_line(line::AbstractString) = any(p -> occursin(p, line), DATA_WRITE_PATTERNS)

"""
    data_lineage(datafiles, codefiles; min_stem_length = 3)

For each data file, the code files that read it and the code files that write
it, by scanning each code line that mentions the data file's basename or stem
(see `data_file_tokens`) and classifying it with `is_write_line`. A code file
that both reads and writes a data file is listed under both.

Pass `references` (the return value of `data_dependency_audit` on the same
files) to scan only the code files already known to mention each data file:
same result, without the all-pairs line scan on large packages.

Returns `Dict(datafile => (readers = Vector{String}, writers = Vector{String}))`.
"""
function data_lineage(datafiles::AbstractVector, codefiles::AbstractVector; min_stem_length::Int = 3,
                      references::Union{Nothing,AbstractDict} = nothing)
    code_lines = Dict{String, Vector{String}}()
    for cf in codefiles
        code_lines[cf] = try
            readlines(cf)
        catch e
            @warn "could not read code file $cf: $e"
            String[]
        end
    end

    lineage = Dict{String, NamedTuple{(:readers, :writers), Tuple{Vector{String}, Vector{String}}}}()
    for df in datafiles
        tokens = data_file_tokens(df; min_stem_length = min_stem_length)
        readers, writers = String[], String[]
        candidates = isnothing(references) ? keys(code_lines) : get(references, df, String[])
        for cf in candidates
            lines = get(code_lines, cf, String[])
            for raw_line in lines
                # Stata local macros (`name') are tempfiles/locals, not data files:
                # `save `rssd_map'' saves a tempfile, not rssd_map.xlsx.
                line = replace(raw_line, r"`[^`']*'" => "")
                any(t -> token_occurs(t, line), tokens) || continue
                if is_write_line(line)
                    cf in writers || push!(writers, cf)
                else
                    cf in readers || push!(readers, cf)
                end
            end
        end
        lineage[df] = (readers = sort(readers), writers = sort(writers))
    end
    return lineage
end

"""
    pipeline_roots(lineage) -> Vector{String}

Data files that some code reads but no code writes: the package's pipeline
starting points. Orphans (neither read nor written) are excluded -- they are
reported by `data_dependency_audit` already.
"""
pipeline_roots(lineage::AbstractDict) =
    sort([df for (df, l) in lineage if !isempty(l.readers) && isempty(l.writers)])

"""
    render_lineage(lineage, pkg_root) -> String

Markdown table of the lineage map with paths relative to `pkg_root`, roots
marked. This is the deterministic input handed to the provenance LLM stage.
"""
function render_lineage(lineage::AbstractDict, pkg_root::AbstractString)
    rel(p) = relpath(p, pkg_root)
    roots = Set(pipeline_roots(lineage))
    io = IOBuffer()
    println(io, "| Data file | Root? | Written by | Read by |")
    println(io, "|-----------|-------|------------|---------|")
    for df in sort(collect(keys(lineage)))
        l = lineage[df]
        w = isempty(l.writers) ? "-" : join(rel.(l.writers), ", ")
        r = isempty(l.readers) ? "-" : join(rel.(l.readers), ", ")
        println(io, "| $(rel(df)) | $(df in roots ? "ROOT" : "") | $w | $r |")
    end
    return String(take!(io))
end
