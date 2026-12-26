# Raw-data provenance stage.
#
# Question: does the package's pipeline start from raw data? A common failure
# is a package whose code begins at a derived dataset (`panel_clean.dta`) while
# the README cites the original source (with a DOI, even) -- every other check
# passes, because the source *is* cited and *some* file *is* loaded, but the
# preprocessing between the two is not in the package.
#
# Definition used here. A pipeline input is acceptably raw if no code in the
# package produces it AND it has one of:
#   - a data citation, ideally a DOI, resolving to the source;
#   - precise access instructions (where, which extract/query, version/date);
#   - for author-generated data (experiment, survey, scraping, simulation
#     inputs), a description of how it was generated, ideally with the
#     instruments or collection code.
# An input no code produces that is visibly processed (merged, cleaned,
# constructed variables, sample restrictions applied) is "derived with no
# upstream code" -- the core finding this stage exists for.
#
# Inputs: `data-lineage.md` (deterministic read/write map with roots marked,
# from `data_lineage`/`render_lineage` in data_dependency_audit.jl), optional
# Stage C `claims.json` data sources, and read-only access to the full
# package (Read/Glob/Grep) so the model can read the README, open code around
# a root, and find files the code loads that aren't shipped (restricted data)
# or whose names are built dynamically.
#
# Same shape as crosscheck.jl: schema-forced single `claude -p` call, prompt
# and flags split out so they are testable without calling `claude`, an
# empty-output guard, deterministic severity counts computed in Julia.

const PROVENANCE_CLASSES = [
    "raw_cited",            # citation/DOI or precise access instructions in the README
    "raw_generated",        # author-generated, with a description of how
    "raw_undocumented",     # looks raw, but no citation or access instructions
    "derived_no_upstream",  # processed data whose producing code is not in the package
    "restricted_simulated", # confidential/licensed input, package ships a simulated stand-in
    "restricted_access_documented", # confidential/licensed input, not shipped, access route given
    "restricted_provided_to_editor", # real confidential data present in the package for verification, not for publication
    "unclear",
]

"""
    RESTRICTED_CLASSES

Classes for confidential or licensed inputs. Their severity depends on
`access_detail` (can an authorized researcher rebuild the exact extract?), not
on the class alone: see `provenance_severity`.
"""
const RESTRICTED_CLASSES = ["restricted_simulated", "restricted_access_documented", "restricted_provided_to_editor"]

const PROVENANCE_JSON_SCHEMA = """
{"type":"object","properties":{
"inputs":{"type":"array","items":{"type":"object","properties":{
  "file":{"type":"string"},
  "in_package":{"type":"boolean"},
  "classification":{"type":"string","enum":["raw_cited","raw_generated","raw_undocumented","derived_no_upstream","restricted_simulated","restricted_access_documented","restricted_provided_to_editor","unclear"]},
  "source":{"type":["string","null"]},
  "citation":{"type":["string","null"]},
  "access_detail":{"type":["string","null"],"enum":["full","partial","none",null]},
  "access_gaps":{"type":["string","null"]},
  "evidence":{"type":"string"},
  "transcription":{"type":["object","null"],"properties":{
    "archival_detail":{"type":"string","enum":["full","partial","none"]},
    "redistribution":{"type":"string","enum":["allowed","forbidden","unstated"]},
    "source_images":{"type":"string","enum":["in_package","external_deposit","to_editor","none"]},
    "image_map":{"type":"string","enum":["present","absent"]},
    "gaps":{"type":["string","null"]}
  },"required":["archival_detail","redistribution","source_images","image_map","gaps"]}
},"required":["file","in_package","classification","source","citation","access_detail","access_gaps","evidence","transcription"]}},
"sources_without_raw_input":{"type":"array","items":{"type":"object","properties":{
  "source":{"type":"string"},
  "issue":{"type":"string"}
},"required":["source","issue"]}},
"imputation_statement":{"type":"object","properties":{
  "status":{"type":"string","enum":["present_none","present_some","absent"]},
  "variables":{"type":["string","null"]},
  "evidence":{"type":"string"}
},"required":["status","variables","evidence"]},
"summary":{"type":"string"}
},"required":["inputs","sources_without_raw_input","imputation_statement","summary"]}
"""

"""
    PROVENANCE_SEVERITY

Severity per non-restricted classification, assigned in Julia (not by the
model) so the counts are auditable from the per-input list. Restricted
classes go through `RESTRICTED_SEVERITY` instead.
"""
const PROVENANCE_SEVERITY = Dict(
    "raw_cited" => "OK",
    "raw_generated" => "OK",
    "raw_undocumented" => "High",
    "derived_no_upstream" => "High",
    "unclear" => "Medium",
)

"""
    RESTRICTED_SEVERITY

Severity of a restricted input by `access_detail`: `full` = an authorized
researcher could rebuild the exact extract (identifiers, fields/variables,
query or sample definition, date); `partial` = provider and dataset identifiable
but the extract is not reproducible as described; `none` (or missing) = the
provider or dataset cannot be identified. Graded on documentation only, never
on who is allowed access (prompt rule; see `provenance_prompt`).
"""
const RESTRICTED_SEVERITY = Dict("full" => "OK", "partial" => "Medium", "none" => "High")

"""
    provenance_severity(input) -> String

"OK", "Medium" or "High" for one classified input.
"""
function provenance_severity(i::AbstractDict)
    c = i["classification"]
    class_sev = if c in RESTRICTED_CLASSES
        d = get(i, "access_detail", nothing)
        RESTRICTED_SEVERITY[isnothing(d) ? "none" : d]
    else
        PROVENANCE_SEVERITY[c]
    end
    return worst_severity(class_sev, transcription_severity(get(i, "transcription", nothing)))
end

const SEVERITY_RANK = Dict("OK" => 0, "Medium" => 1, "High" => 2)

"""
    worst_severity(a, b) -> String

The more severe of two severities ("OK" < "Medium" < "High").
"""
worst_severity(a::AbstractString, b::AbstractString) = SEVERITY_RANK[a] >= SEVERITY_RANK[b] ? a : b

"""
    transcription_severity(t) -> String

Severity of the archival-provenance block of an input the authors transcribed
from documents (archives, court records, newspapers, firm reports,
administrative forms); `nothing` (not transcribed, or a `provenance.json`
written before this field existed) is "OK". JPE policy: if the archive allows
sharing its content, images of ALL source documents must be provided (in the
package or a cited external deposit); if it forbids sharing, all images go to
the editor. An unstated redistribution status counts as allowed: the authors
must find out.

- High: archive cannot be identified (`archival_detail = none`); no images at
  all; sharing allowed or unstated but images are not public.
- Medium: archive only partly identified; images without an image-to-record map.
"""
function transcription_severity(t)
    t isa AbstractDict || return "OK"
    imgs = t["source_images"]
    public = imgs in ("in_package", "external_deposit")
    high = t["archival_detail"] == "none" || imgs == "none" ||
           (t["redistribution"] in ("allowed", "unstated") && !public)
    high && return "High"
    (t["archival_detail"] == "partial" || t["image_map"] == "absent") && return "Medium"
    return "OK"
end

"""
    imputation_severity(result) -> String

Severity of the package-level imputation/simulation statement. JPE requires an
explicit statement (even "no values were imputed or simulated") whenever the
package has inputs the authors transcribed from documents; silence there is
"Medium". Otherwise, or for a `provenance.json` without the field, "OK".
"""
function imputation_severity(result::AbstractDict)
    s = get(result, "imputation_statement", nothing)
    s isa AbstractDict || return "OK"
    transcribed = any(i -> get(i, "transcription", nothing) isa AbstractDict, result["inputs"])
    return transcribed && s["status"] == "absent" ? "Medium" : "OK"
end

"""
    provenance_prompt(bundle_dir, pkg_dir)

Prompt for the provenance call. Both directories are stated as absolute paths
(and granted via `--add-dir` in `build_provenance_cmd`).
"""
function provenance_prompt(bundle_dir::String, pkg_dir::String)
    """
    You are assisting a journal data editor. Decide whether this replication
    package's pipeline starts from RAW data, or from derived data whose
    preprocessing is not in the package.

    The full replication package is at $pkg_dir (read-only; use Glob/Grep/Read).
    Supporting files are in $bundle_dir:
    - data-lineage.md: a static map of which code files read and which write each
      data file in the package. Rows marked ROOT are read by code but written by no
      code: the pipeline's starting points. This map is a string-matching heuristic,
      a lead, not ground truth (it misses dynamically built file names).
    - data_sources.json: data sources the paper itself names (from an earlier LLM
      pass over the paper), or "(not available)".

    Definition. A pipeline input is acceptably RAW if no code in the package produces
    it AND the README gives one of:
    - a data citation (ideally a DOI) identifying the source;
    - precise access instructions: where to get it, which extract/query/variables,
      version or download date;
    - for data the authors generated themselves (experiment, survey, scraping,
      fieldwork), a description of how it was generated, ideally with the
      instruments or collection code.

    Steps:
    1. Find and read the README (any format) in the package. It may be a PDF or Word
       file with another name (e.g. *descriptions*, *data_availability*, *read_me*),
       and there may be several: read every documentation file before concluding
       that the package has no README.
    2. Determine the pipeline inputs: every ROOT in data-lineage.md, plus data files
       the code loads that are NOT in the package (restricted or to-be-downloaded
       data; grep the main/master script and the scripts that read ROOTs). Correct
       the lineage map where code shows it is wrong (e.g. a ROOT that some script
       does write under a dynamically built name is not an input).
    3. Classify each input:
       - "raw_cited": README cites it or gives precise access instructions.
       - "raw_generated": authors generated it AND the README says how: the method
         and the underlying sources (e.g. which lists a crosswalk was matched from,
         where hand-collected dates come from, the experiment/survey protocol).
         A README that only says "constructed by the authors" or describes the
         file's contents without method or sources is "raw_undocumented".
       - "raw_undocumented": looks like original source data, but the README gives no
         citation or access route for it.
       - "derived_no_upstream": already processed (merged, cleaned, constructed
         variables, sample restrictions, collapsed/aggregated, names like *_clean,
         *_final, *_merged, analysis_sample, panel) and the code that produced it
         is not in the package. Look inside the file's name, its variables if cheap
         to see (e.g. a CSV header), and how the reading script uses it.
       - "restricted_simulated": the real input is confidential or licensed, and the
         package ships a simulated/synthetic stand-in in its place.
       - "restricted_access_documented": the real input is confidential or licensed
         and not shipped (no stand-in); the README describes how to get it.
       - "restricted_provided_to_editor": the REAL confidential or licensed input IS
         present in the package (often in a folder named like confidential/,
         not_for_publication/, restricted/), supplied for verification but not for
         publication. Use this even if a synthetic stand-in with the same name also
         exists elsewhere, and even if the README says "not provided" (the README is
         often written for the public version).
       - "unclear": cannot tell.
       For the restricted classes, set `access_detail`. It grades ONLY how
       precisely the README documents the extract, from the point of view of a
       researcher who HAS been granted access to the provider. Who may obtain access
       (Fed staff only, licence holders, confidential identities) must NOT change the
       grade; note access restrictions in `evidence` instead.
       - "full": that researcher could rebuild the exact extract from the README
         (identifiers such as tickers/RICs/series or variable codes, fields, the query
         or sample definition, and the extraction date).
       - "partial": the provider and the dataset/form/series are identifiable, but
         the extract is not reproducible as described (missing identifiers, fields,
         sample definition or date).
       - "none": the provider or the dataset itself cannot be identified from the
         README. In `access_gaps` list
       concretely what is missing (e.g. "no Bloomberg tickers or fields"), or null.
       For all other classes set `access_detail` and `access_gaps` to null.
       In `source` name the original source it comes from if identifiable; in
       `citation` quote the README's citation/DOI/URL for it, or null. In
       `evidence` say concretely why (README section, script and what it does).
    4. Exclude from `inputs` any file whose producing code IS in the package (a
       shipped intermediate, even if a step that writes it is skipped by default or
       writes it through a path set in a config file): it is not a pipeline input.
       Read the candidate producing script to confirm before excluding.
    5. Reverse check: list in `sources_without_raw_input` each data source cited in
       the README or named in data_sources.json for which the code has no input at
       all (e.g. README cites the CPS with a DOI, but code starts from a merged
       panel; or the paper names a source that no code reads). Do NOT list a source
       that is already covered by an entry in `inputs` (including restricted and
       simulated ones): its documentation is judged there, not here. Grep the code
       for the source before listing it.

    6. Transcribed data. For each input whose underlying source the AUTHORS transcribed,
       digitized or hand-collected from documents (archives, court records, newspapers,
       firm reports, balance sheets, administrative forms, historical publications),
       fill `transcription`, WHATEVER its classification: a derived file built from
       author-digitized records (e.g. `derived_no_upstream`) gets it too. For every
       other input set it to null (including a dataset someone else transcribed that
       the authors cite).
       - `archival_detail`: "full" = the README names the archive or institution and
         the collection, with box/folder/file (or equivalent) identifiers, so a
         researcher could find the documents; "partial" = archive or collection named
         but documents not locatable; "none" = the documents' location is not given.
       - `redistribution`: does the README state whether the archive's terms allow
         sharing copies of the documents? "allowed", "forbidden", or "unstated".
       - `source_images`: images (scans, photos, PDFs) of the source documents:
         "in_package" (check the file system), "external_deposit" (README cites a
         deposit, e.g. a DOI, holding them), "to_editor" (README says they were given
         to the editor confidentially), "none".
       - `image_map`: "present" if a table maps image files to the records they back
         (unit, year, document, archive reference), else "absent".
       - `gaps`: concretely what is missing, or null.
    7. Imputation statement (package level, `imputation_statement`). Read the README
       for an explicit statement on imputed, simulated, interpolated or placeholder
       values. "present_none": the README explicitly says no values are imputed or
       simulated. "present_some": it names variables with such values (list them in
       `variables`, with the method if given). "absent": the README says nothing
       about it; silence is "absent", never "present_none". Quote the passage or
       name the section in `evidence`.

    One entry per dataset, not per file: files of the same series (yearly or monthly
    files, format copies such as .dta/.csv/.xlsx of one table, per-institution
    downloads) form one entry. Report one representative path in `file` and name
    the siblings in `evidence`. Severity counts are per entry.

    `in_package`: decide it by checking the file system (Glob for the file's name
    anywhere under $pkg_dir), NEVER from what the README says. If the README says a
    file is not provided but it exists, set `in_package` true and note the mismatch
    in `evidence`. Report the real file's path, not a stand-in's, when both exist.

    Paths: report `file` relative to $pkg_dir. Do not run code. Do not invent
    citations, DOIs, or file contents you did not see. `summary`: 2-4 sentences
    for the data editor on whether the package starts from raw data.
    """
end

"""
    build_provenance_cmd(bundle_dir, pkg_dir; effort = "medium")

Headless `claude -p` call, same budget discipline as `build_crosscheck_cmd`
(`--safe-mode`, schema-forced output, `CLAUDE_MODEL`), but with
`Read`/`Glob`/`Grep` since the model must look at the README and code. Both
directories are granted with `--add-dir`: without it reads are silently
denied and the schema still yields a valid, empty answer.
"""
function build_provenance_cmd(bundle_dir::String, pkg_dir::String; effort::String = "medium")
    bin = claude_binary()
    isnothing(bin) && error("claude CLI not found on PATH")

    with_claude_jpe_env(
        `$bin -p $(provenance_prompt(bundle_dir, pkg_dir))
         --output-format json --tools Read,Glob,Grep --safe-mode --effort $effort --model $CLAUDE_MODEL
         --add-dir $bundle_dir --add-dir $pkg_dir
         --json-schema $PROVENANCE_JSON_SCHEMA`,
    )
end

"""
    count_roots(lineage_md::AbstractString) -> Int

Number of ROOT rows in a `render_lineage` table.
"""
count_roots(lineage_md::AbstractString) = count(l -> occursin(r"^\|[^|]*\|\s*ROOT\s*\|", l), split(lineage_md, '\n'))

"""
    check_inputs(parsed, n_roots)

Throw if the lineage map has roots but the model classified no inputs: the
schema accepts an empty array, so a denied-reads run would otherwise look
like success. Keeps the CLI's diagnostics in the error.
"""
function check_inputs(parsed::AbstractDict, n_roots::Integer)
    (n_roots == 0 || !isempty(parsed["structured_output"]["inputs"])) && return nothing
    error("""
    provenance stage returned no inputs for $n_roots pipeline root(s).
    num_turns: $(get(parsed, "num_turns", "?"))
    stop_reason: $(get(parsed, "stop_reason", "?"))
    permission_denials: $(JSON.json(get(parsed, "permission_denials", [])))
    reply: $(first(string(get(parsed, "result", "")), 2000))""")
end

"""
    write_provenance_bundle(bundle_dir, gen_dir)

Copy the stage's inputs from `gen_dir` (the precheck output folder) into
`bundle_dir`: `data-lineage.md`, and the `data_sources` of `claims.json` as
`data_sources.json`. Missing inputs become "(not available)".
"""
function write_provenance_bundle(bundle_dir::String, gen_dir::String)
    write(joinpath(bundle_dir, "data-lineage.md"),
          read_or_placeholder(joinpath(gen_dir, "data-lineage.md"), "(not available)"))
    claims_path = joinpath(gen_dir, "claims.json")
    sources = isfile(claims_path) ? JSON.json(get(JSON.parse(read(claims_path, String)), "data_sources", []), 2) : "(not available)"
    write(joinpath(bundle_dir, "data_sources.json"), sources)
    return bundle_dir
end

"""
    run_claude_provenance(pkg_dir, gen_dir; effort = "medium")

Run the provenance stage on the package at `pkg_dir` (must be the COMPLETE
package with data files, not a .gitignore-filtered checkout) using the
precheck outputs in `gen_dir`. Returns
`(result = <structured_output>, cost_usd = <reported cost>)`, with the
deterministic `scan_rng_construction(pkg_dir)` added to `result` as
`rng_in_construction` (`nothing` if that scan fails, which the report states;
the paid call's result is kept).
"""
function run_claude_provenance(pkg_dir::String, gen_dir::String; effort::String = "medium")
    bundle_dir = mktempdir()
    try
        write_provenance_bundle(bundle_dir, gen_dir)
        parsed = run_claude_json(build_provenance_cmd(bundle_dir, abspath(pkg_dir); effort = effort))
        check_inputs(parsed, count_roots(read(joinpath(bundle_dir, "data-lineage.md"), String)))
        result = parsed["structured_output"]
        result["rng_in_construction"] = try
            scan_rng_construction(pkg_dir)
        catch e
            @warn "random-number scan of construction code failed: $e"
            nothing
        end
        return (result = result, cost_usd = get(parsed, "total_cost_usd", missing))
    finally
        rm(bundle_dir; recursive = true, force = true)
    end
end

"""
    provenance_counts(inputs) -> Dict

Counts per classification and per severity (`provenance_severity`).
"""
function provenance_counts(inputs::AbstractVector)
    by_class = Dict(c => count(i -> i["classification"] == c, inputs) for c in PROVENANCE_CLASSES)
    by_sev = Dict(s => count(i -> provenance_severity(i) == s, inputs) for s in ("OK", "Medium", "High"))
    return Dict("by_classification" => by_class, "by_severity" => by_sev, "n_inputs" => length(inputs))
end

"""
    provenance_totals(result) -> Dict

Issue counts for the whole stage, as the report's verdict uses them: per-input
severities (`provenance_counts`) plus the package-level findings, each counted
once: cited sources with no raw input (High), the imputation statement
(`imputation_severity`) and random draws in construction code
(`rng_construction_severity`). Keys `"High"`, `"Medium"`, plus the parts
(`"inputs"`, `"unbacked_sources"`, `"imputation"`, `"rng"`).
"""
function provenance_totals(result::AbstractDict)
    c = provenance_counts(result["inputs"])["by_severity"]
    n_unbacked = length(result["sources_without_raw_input"])
    imp, rng = imputation_severity(result), rng_construction_severity(result)
    pkg = (imp, rng)
    return Dict(
        "High" => c["High"] + n_unbacked + count(==("High"), pkg),
        "Medium" => c["Medium"] + count(==("Medium"), pkg),
        "inputs" => c, "unbacked_sources" => n_unbacked, "imputation" => imp, "rng" => rng,
    )
end

"""
    render_provenance_report(result) -> String

Markdown report: caveats, verdict line, counts, high-severity inputs first,
then sources without a raw input, then everything else.
"""
function render_provenance_report(result::AbstractDict)
    inputs = result["inputs"]
    unbacked = result["sources_without_raw_input"]
    counts = provenance_counts(inputs)
    sev(i) = provenance_severity(i)

    io = IOBuffer()
    println(io, "### Raw-Data Provenance\n")
    println(io, "_Generated on $(Dates.now())_\n")
    println(io, """
    **Caveats:** static review by an LLM, no code was run. The starting points come
    from a string-matching map of which code reads/writes each file, corrected by the
    model where it read the code. Treat findings as leads for the replicator.
    """)
    totals = provenance_totals(result)
    imp_sev, rng_sev = totals["imputation"], totals["rng"]
    n_high, n_med = totals["High"], totals["Medium"]
    verdict = n_high > 0 ? "❌ $n_high high-severity issue(s): see the sections below." :
              isempty(inputs) ? "⚠️ No pipeline inputs identified: nothing was checked, review by hand." :
              n_med > 0 ? "🟡 No high-severity issue, but $n_med item(s) need review." :
              "✅ Pipeline appears to start from documented raw data."
    println(io, "**Verdict:** $verdict\n")
    println(io, result["summary"], "\n")

    println(io, "| Classification | n |")
    println(io, "|----------------|---|")
    for c in PROVENANCE_CLASSES
        println(io, "| $c | $(counts["by_classification"][c]) |")
    end
    println(io, "| sources without raw input | $(length(unbacked)) |\n")

    function item(i)
        icon = sev(i) == "High" ? "❌" : (sev(i) == "Medium" ? "🟡" : "✅")
        loc = i["in_package"] ? "" : " (not in package)"
        println(io, "$icon **`$(i["file"])`**$loc — $(i["classification"])")
        isnothing(i["source"]) || println(io, "- source: $(i["source"])")
        isnothing(i["citation"]) || println(io, "- citation: $(i["citation"])")
        d = get(i, "access_detail", nothing)
        isnothing(d) || println(io, "- access detail: $d")
        g = get(i, "access_gaps", nothing)
        isnothing(g) || println(io, "- missing: $g")
        t = get(i, "transcription", nothing)
        if t isa AbstractDict
            println(io, "- transcribed from documents: archive detail $(t["archival_detail"]), " *
                        "redistribution $(t["redistribution"]), source images $(t["source_images"]), " *
                        "image map $(t["image_map"])")
            isnothing(t["gaps"]) || println(io, "- archival gaps: $(t["gaps"])")
        end
        println(io, "- $(i["evidence"])\n")
    end

    high = filter(i -> sev(i) == "High", inputs)
    if !isempty(high)
        println(io, "#### Inputs needing attention\n")
        foreach(item, high)
    end
    med = filter(i -> sev(i) == "Medium", inputs)
    if !isempty(med)
        println(io, "#### Incomplete access documentation or unclear\n")
        foreach(item, med)
    end
    if !isempty(unbacked)
        println(io, "#### Cited sources with no raw input in the code\n")
        for u in unbacked
            println(io, "❌ **$(u["source"])** — $(u["issue"])\n")
        end
    end
    if haskey(result, "rng_in_construction") && isnothing(result["rng_in_construction"])
        println(io, "#### Random-number calls in code that writes data\n")
        println(io, "🟡 **Not checked:** the scan of the code failed (see the run log). Check by hand whether scripts that build data files draw random numbers.\n")
    elseif rng_sev != "OK"
        println(io, "#### Random-number calls in code that writes data\n")
        imp = get(result, "imputation_statement", nothing)
        disclosed = imp isa AbstractDict && imp["status"] == "present_some"
        println(io, rng_sev == "High" ?
            "❌ Scripts that build intermediate data files draw random numbers, but the README states that no values are imputed or simulated. Check whether these draws end up in data presented as measured.\n" :
            disclosed ?
            "🟡 Scripts that build intermediate data files draw random numbers; the README discloses some imputed or simulated values. Check that the disclosure covers these draws.\n" :
            "🟡 Scripts that build intermediate data files draw random numbers, and the README says nothing about imputed or simulated values. Check whether the draws are estimation (e.g. simulated moments) or end up in data presented as measured.\n")
        for f in result["rng_in_construction"]
            println(io, "- **`$(f["script"])`** writes $(join(("`$w`" for w in f["writes"]), ", "))")
            for c in f["calls"]
                println(io, "  - line $(c["line"]): `$(c["code"])`")
            end
        end
        println(io)
    end
    imp = get(result, "imputation_statement", nothing)
    if imp isa AbstractDict
        println(io, "#### Imputation / simulation statement\n")
        icon = imp_sev == "Medium" ? "🟡" : (imp["status"] == "absent" ? "ℹ️" : "✅")
        vars = isnothing(imp["variables"]) ? "" : " ($(imp["variables"]))"
        println(io, "$icon **$(imp["status"])**$vars — $(imp["evidence"])\n")
    end
    rest = filter(i -> sev(i) == "OK", inputs)
    if !isempty(rest)
        println(io, "#### Other inputs\n")
        foreach(item, rest)
    end
    return String(take!(io))
end
