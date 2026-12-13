@testsnippet ProvenanceFixture begin
    # Good package: raw.csv is downloaded data, clean.do builds panel_clean.dta,
    # analysis.do uses it. Bad package: ships only panel_clean.dta.
    function make_pkg(root; good::Bool)
        pkg = joinpath(root, good ? "good" : "bad")
        mkpath(joinpath(pkg, "data"))
        mkpath(joinpath(pkg, "code"))
        write(joinpath(pkg, "data", "panel_clean.dta"), "fake")
        if good
            write(joinpath(pkg, "data", "raw.csv"), "id,year,wage\n1,2000,10\n")
            write(joinpath(pkg, "code", "clean.do"), """
            import delimited "data/raw.csv", clear
            keep if year >= 2000
            save "data/panel_clean.dta", replace
            """)
        end
        write(joinpath(pkg, "code", "analysis.do"), """
        use "data/panel_clean.dta", clear
        reg wage year
        """)
        datafiles = [joinpath(pkg, "data", f) for f in readdir(joinpath(pkg, "data"))]
        codefiles = [joinpath(pkg, "code", f) for f in readdir(joinpath(pkg, "code"))]
        return pkg, datafiles, codefiles
    end
end

@testitem "is_write_line - per-language write patterns" begin
    using PackageScanner
    for l in ["save \"data/x.dta\", replace", "  quietly save x.dta", "export delimited using \"x.csv\"",
              "saveRDS(df, \"x.rds\")", "write.csv(df, \"x.csv\")", "readr::write_csv(df, 'x.csv')",
              "data.table::fwrite(dt, 'x.csv')", "df.to_parquet('x.parquet')", "pickle.dump(obj, f)",
              "CSV.write(\"x.csv\", df)", "writetable(T, 'x.csv')"]
        @test PackageScanner.is_write_line(l)
    end
    for l in ["use \"data/x.dta\", clear", "import delimited \"x.csv\"", "merge 1:1 id using x.dta",
              "df <- readRDS(\"x.rds\")", "pd.read_csv('x.csv')", "CSV.read(\"x.csv\", DataFrame)",
              "T = readtable('x.csv')"]
        @test !PackageScanner.is_write_line(l)
    end
end

@testitem "data_lineage + pipeline_roots - good package roots at raw.csv" setup = [ProvenanceFixture] begin
    using PackageScanner
    mktempdir() do root
        pkg, datafiles, codefiles = make_pkg(root; good = true)
        lin = PackageScanner.data_lineage(datafiles, codefiles)
        clean = joinpath(pkg, "data", "panel_clean.dta")
        raw = joinpath(pkg, "data", "raw.csv")
        @test lin[clean].writers == [joinpath(pkg, "code", "clean.do")]
        @test lin[clean].readers == [joinpath(pkg, "code", "analysis.do")]
        @test lin[raw].readers == [joinpath(pkg, "code", "clean.do")]
        @test isempty(lin[raw].writers)
        @test PackageScanner.pipeline_roots(lin) == [raw]

        md = PackageScanner.render_lineage(lin, pkg)
        @test occursin("| data/raw.csv | ROOT | - | code/clean.do |", md)
        @test occursin("| data/panel_clean.dta |  | code/clean.do | code/analysis.do |", md)
        @test PackageScanner.count_roots(md) == 1
    end
end

@testitem "data_lineage + pipeline_roots - bad package roots at derived file" setup = [ProvenanceFixture] begin
    using PackageScanner
    mktempdir() do root
        pkg, datafiles, codefiles = make_pkg(root; good = false)
        lin = PackageScanner.data_lineage(datafiles, codefiles)
        @test PackageScanner.pipeline_roots(lin) == [joinpath(pkg, "data", "panel_clean.dta")]
    end
end

@testitem "pipeline_roots - orphans are not roots" begin
    using PackageScanner
    lin = Dict("a.csv" => (readers = String[], writers = String[]),
               "b.csv" => (readers = ["x.do"], writers = String[]))
    @test PackageScanner.pipeline_roots(lin) == ["b.csv"]
end

@testitem "PROVENANCE_JSON_SCHEMA - parses, enum matches PROVENANCE_CLASSES" begin
    using PackageScanner, JSON
    schema = JSON.parse(PackageScanner.PROVENANCE_JSON_SCHEMA)
    @test Set(keys(schema["properties"])) == Set(["inputs", "sources_without_raw_input", "summary"])
    props = schema["properties"]["inputs"]["items"]["properties"]
    @test Set(props["classification"]["enum"]) == Set(PackageScanner.PROVENANCE_CLASSES)
    @test Set(keys(PackageScanner.PROVENANCE_SEVERITY)) ∪ Set(PackageScanner.RESTRICTED_CLASSES) ==
          Set(PackageScanner.PROVENANCE_CLASSES)
    @test Set(props["access_detail"]["enum"]) == Set(["full", "partial", "none", nothing])
    @test "access_gaps" in schema["properties"]["inputs"]["items"]["required"]
end

@testitem "provenance_prompt - names both dirs and the raw-data definition" begin
    using PackageScanner
    p = PackageScanner.provenance_prompt("/tmp/bundle", "/tmp/pkg")
    @test occursin("/tmp/bundle", p) && occursin("/tmp/pkg", p)
    @test occursin("DOI", p)
    @test occursin("derived_no_upstream", p)
    @test occursin("NOT in the package", p)
end

@testitem "build_provenance_cmd - tools, add-dir for both dirs, schema, model" begin
    using PackageScanner
    if isnothing(PackageScanner.claude_binary())
        @test_throws ErrorException PackageScanner.build_provenance_cmd("/tmp/b", "/tmp/p")
    else
        args = PackageScanner.build_provenance_cmd("/tmp/b", "/tmp/p").exec
        @test args[findfirst(==("--tools"), args) + 1] == "Read,Glob,Grep"
        adds = [args[i + 1] for i in eachindex(args) if args[i] == "--add-dir"]
        @test Set(adds) == Set(["/tmp/b", "/tmp/p"])
        @test "--safe-mode" in args
        @test args[findfirst(==("--model"), args) + 1] == PackageScanner.CLAUDE_MODEL
        @test args[findfirst(==("--json-schema"), args) + 1] == PackageScanner.PROVENANCE_JSON_SCHEMA
    end
end

@testitem "check_inputs - throws on empty inputs only when roots exist" begin
    using PackageScanner
    empty = Dict("structured_output" => Dict("inputs" => []), "num_turns" => 1)
    @test_throws ErrorException PackageScanner.check_inputs(empty, 2)
    @test isnothing(PackageScanner.check_inputs(empty, 0))
    full = Dict("structured_output" => Dict("inputs" => [Dict("file" => "x")]))
    @test isnothing(PackageScanner.check_inputs(full, 2))
end

@testitem "write_provenance_bundle - copies lineage, extracts data_sources, placeholders" begin
    using PackageScanner, JSON
    mktempdir() do gen
        mktempdir() do b
            PackageScanner.write_provenance_bundle(b, gen)
            @test read(joinpath(b, "data-lineage.md"), String) == "(not available)"
            @test read(joinpath(b, "data_sources.json"), String) == "(not available)"
        end
        write(joinpath(gen, "data-lineage.md"), "| a | ROOT | - | x |")
        write(joinpath(gen, "claims.json"), JSON.json(Dict("data_sources" => [Dict("name" => "CPS")], "tables" => [])))
        mktempdir() do b
            PackageScanner.write_provenance_bundle(b, gen)
            @test occursin("ROOT", read(joinpath(b, "data-lineage.md"), String))
            @test JSON.parse(read(joinpath(b, "data_sources.json"), String))[1]["name"] == "CPS"
        end
    end
end

@testitem "provenance_counts + render_provenance_report" begin
    using PackageScanner
    result = Dict(
        "inputs" => [
            Dict("file" => "data/panel_clean.dta", "in_package" => true, "classification" => "derived_no_upstream",
                 "source" => "CPS", "citation" => "doi:10.1/cps", "evidence" => "cleaned panel, no code builds it"),
            Dict("file" => "data/raw.csv", "in_package" => true, "classification" => "raw_cited",
                 "source" => "BLS", "citation" => nothing, "evidence" => "README section 2"),
            Dict("file" => "restricted/irs.dta", "in_package" => false, "classification" => "unclear",
                 "source" => nothing, "citation" => nothing, "evidence" => "loaded by main.do"),
        ],
        "sources_without_raw_input" => [Dict("source" => "CPS", "issue" => "only derived panel loaded")],
        "summary" => "Starts downstream.",
    )
    c = PackageScanner.provenance_counts(result["inputs"])
    @test c["by_severity"] == Dict("OK" => 1, "Medium" => 1, "High" => 1)
    @test c["by_classification"]["derived_no_upstream"] == 1
    @test c["n_inputs"] == 3

    r = PackageScanner.render_provenance_report(result)
    @test occursin("❌ 2 high-severity issue(s)", r)
    @test occursin("data/panel_clean.dta", r) && occursin("doi:10.1/cps", r)
    @test occursin("(not in package)", r)
    @test occursin("Cited sources with no raw input", r)
    @test findfirst("panel_clean", r).start < findfirst("data/raw.csv", r).start  # high first

    ok = Dict("inputs" => [result["inputs"][2]], "sources_without_raw_input" => [], "summary" => "Fine.")
    @test occursin("✅ Pipeline appears to start", PackageScanner.render_provenance_report(ok))
end

@testitem "data_lineage - references prefilter gives identical result" setup = [ProvenanceFixture] begin
    using PackageScanner
    mktempdir() do root
        pkg, datafiles, codefiles = make_pkg(root; good = true)
        out = joinpath(root, "generated"); mkpath(out)
        refs = PackageScanner.data_dependency_audit(datafiles, codefiles, out)
        @test PackageScanner.data_lineage(datafiles, codefiles; references = refs) ==
              PackageScanner.data_lineage(datafiles, codefiles)
    end
end

@testitem "render_provenance_report - zero inputs is a warning, not a pass" begin
    using PackageScanner
    r = PackageScanner.render_provenance_report(Dict("inputs" => [], "sources_without_raw_input" => [], "summary" => "x"))
    @test occursin("⚠️ No pipeline inputs identified", r)
    @test !occursin("✅", r)
end

@testitem "provenance_severity - restricted inputs graded by access_detail" begin
    using PackageScanner
    sev(c, d) = PackageScanner.provenance_severity(Dict("classification" => c, "access_detail" => d))
    @test sev("restricted_simulated", "full") == "OK"
    @test sev("restricted_simulated", "partial") == "Medium"
    @test sev("restricted_access_documented", "none") == "High"
    @test sev("restricted_access_documented", nothing) == "High"
    @test sev("raw_cited", nothing) == "OK"
    @test sev("derived_no_upstream", nothing) == "High"
end

@testitem "render_provenance_report - partial access gives yellow verdict and gaps" begin
    using PackageScanner
    i = Dict("file" => "data/bbg.dta", "in_package" => true, "classification" => "restricted_simulated",
             "source" => "Bloomberg", "citation" => "Bloomberg L.P.", "access_detail" => "partial",
             "access_gaps" => "no tickers or fields", "evidence" => "simulated stand-in")
    r = PackageScanner.render_provenance_report(Dict("inputs" => [i], "sources_without_raw_input" => [], "summary" => "x"))
    @test occursin("🟡 Starts from raw data, but 1 input(s)", r)
    @test occursin("missing: no tickers or fields", r)
    @test occursin("Incomplete access documentation", r)
end

@testitem "data_lineage - Stata local-macro tempfile is not a write of the data file" begin
    using PackageScanner
    mktempdir() do pkg
        df = joinpath(pkg, "rssd_map.xlsx"); write(df, "x")
        cf = joinpath(pkg, "a.do")
        write(cf, "tempfile rssd_map\nimport excel \"rssd_map.xlsx\", clear\nsave `rssd_map', replace\n")
        lin = PackageScanner.data_lineage([df], [cf])
        @test isempty(lin[df].writers)
        @test lin[df].readers == [cf]
    end
end

@testitem "provenance_prompt - access_detail grades documentation, not who may access" begin
    using PackageScanner
    p = PackageScanner.provenance_prompt("/tmp/b", "/tmp/p")
    @test occursin("HAS been granted access", p)
    @test occursin("must NOT change the", p)
    @test occursin("provider or the dataset itself cannot be identified", p)
end

@testitem "provenance - provided-to-editor class and file-system in_package rule" begin
    using PackageScanner, JSON
    @test "restricted_provided_to_editor" in PackageScanner.PROVENANCE_CLASSES
    @test "restricted_provided_to_editor" in PackageScanner.RESTRICTED_CLASSES
    enum = JSON.parse(PackageScanner.PROVENANCE_JSON_SCHEMA)["properties"]["inputs"]["items"]["properties"]["classification"]["enum"]
    @test Set(enum) == Set(PackageScanner.PROVENANCE_CLASSES)
    sev = PackageScanner.provenance_severity
    @test sev(Dict("classification" => "restricted_provided_to_editor", "access_detail" => "partial")) == "Medium"
    p = PackageScanner.provenance_prompt("/tmp/b", "/tmp/p")
    @test occursin("NEVER from what the README says", p)
    @test occursin("restricted_provided_to_editor", p)
end

@testitem "provenance_prompt - raw_generated needs method and sources" begin
    using PackageScanner
    p = PackageScanner.provenance_prompt("/tmp/b", "/tmp/p")
    @test occursin("constructed by the authors", p)
    @test occursin("without method or sources is \"raw_undocumented\"", p)
end

@testitem "provenance_prompt - one entry per dataset" begin
    using PackageScanner
    @test occursin("One entry per dataset, not per file", PackageScanner.provenance_prompt("/tmp/b", "/tmp/p"))
end
