@testitem "rng_calls - per language, comments ignored" begin
    using PackageScanner
    mktempdir() do d
        f(name, txt) = (p = joinpath(d, name); write(p, txt); p)
        st = f("a.do", """
        * set seed 1 in a comment
        // runiform() also a comment
        /* gen x = rnormal()
           still comment rnormal() */
        set seed 123456789
        gen ta = capital * runiform(0.45, 0.60)   // fabricate
        gen y = uniform()
        regress y x
        """)
        c = PackageScanner.rng_calls(st)
        @test [x.line for x in c] == [5, 6, 7]
        @test occursin("runiform(0.45", c[2].code)

        r = f("b.R", "# set.seed(1)\nset.seed(42)\nx <- rnorm(10)\ny <- sample(1:10)\nz <- runif(5) # draw\n")
        @test [x.line for x in PackageScanner.rng_calls(r)] == [2, 3, 5]
        py = f("c.py", "import numpy as np\nnp.random.seed(0)\nrng = np.random.default_rng(1)\nrandom.uniform(0, 1)\n# np.random.rand()\n")
        @test [x.line for x in PackageScanner.rng_calls(py)] == [2, 3, 4]
        jl = f("d.jl", "using Random\nRandom.seed!(1)\nx = randn(10)\nstrand(x)\n# rand()\n")
        @test [x.line for x in PackageScanner.rng_calls(jl)] == [2, 3]
        m = f("e.m", "rng(0)\nx = randn(5,1); % rand\noperand(3)\n")
        @test [x.line for x in PackageScanner.rng_calls(m)] == [1, 2]
        @test isempty(PackageScanner.rng_calls(f("g.sas", "data x; x = ranuni(1); run;")))
        @test PackageScanner.code_language("X.DO") == :stata
    end
end

@testitem "rng_in_construction - only scripts that write data" begin
    using PackageScanner
    mktempdir() do pkg
        mkpath(joinpath(pkg, "data")); mkpath(joinpath(pkg, "code"))
        write(joinpath(pkg, "data", "firms.dta"), "x")
        write(joinpath(pkg, "data", "raw.csv"), "id\n1\n")
        build = joinpath(pkg, "code", "build.do")
        write(build, """
        import delimited "data/raw.csv", clear
        gen total_assets = 100 * runiform(0.45, 0.60)
        save "data/firms.dta", replace
        """)
        boot = joinpath(pkg, "code", "analysis.do")
        write(boot, """
        use "data/firms.dta", clear
        set seed 1
        bootstrap: regress y x
        """)
        clean = joinpath(pkg, "code", "clean.do")
        write(clean, "use \"data/firms.dta\", clear\nsave \"data/firms.dta\", replace\n")
        datafiles = [joinpath(pkg, "data", f) for f in ("firms.dta", "raw.csv")]
        lin = PackageScanner.data_lineage(datafiles, [build, boot, clean])
        out = PackageScanner.rng_in_construction(lin, pkg)
        @test length(out) == 1                       # analysis.do draws but writes no data; clean.do writes but draws nothing
        @test out[1]["script"] == joinpath("code", "build.do")
        @test out[1]["writes"] == [joinpath("data", "firms.dta")]
        @test out[1]["calls"][1]["line"] == 2

        scanned = PackageScanner.scan_rng_construction(pkg)
        @test [f["script"] for f in scanned] == [joinpath("code", "build.do")]
    end
end

@testitem "rng_construction_severity - graded against imputation statement" begin
    using PackageScanner
    f = [Dict("script" => "build.do", "writes" => ["firms.dta"], "calls" => [Dict("line" => 2, "code" => "runiform()")])]
    st(s) = Dict("status" => s, "variables" => nothing, "evidence" => "e")
    sev = PackageScanner.rng_construction_severity
    @test sev(Dict("rng_in_construction" => f, "imputation_statement" => st("absent"))) == "High"
    @test sev(Dict("rng_in_construction" => f, "imputation_statement" => st("present_none"))) == "High"
    @test sev(Dict("rng_in_construction" => f, "imputation_statement" => st("present_some"))) == "Medium"
    @test sev(Dict("rng_in_construction" => f)) == "High"
    @test sev(Dict("rng_in_construction" => [], "imputation_statement" => st("absent"))) == "OK"
    @test sev(Dict("rng_in_construction" => nothing)) == "OK"
    @test sev(Dict{String,Any}()) == "OK"
end

@testitem "render_provenance_report - random-number calls section" begin
    using PackageScanner
    i = Dict("file" => "data/raw.csv", "in_package" => true, "classification" => "raw_cited",
             "source" => "BLS", "citation" => "doi:x", "evidence" => "README", "transcription" => nothing)
    f = [Dict("script" => "code/build.do", "writes" => ["data/firms.dta"],
              "calls" => [Dict("line" => 2, "code" => "gen ta = k * runiform(0.45, 0.60)")])]
    base = Dict("inputs" => [i], "sources_without_raw_input" => [], "summary" => "x", "rng_in_construction" => f,
                "imputation_statement" => Dict("status" => "absent", "variables" => nothing, "evidence" => "silent"))
    r = PackageScanner.render_provenance_report(base)
    @test occursin("❌ 1 high-severity issue(s)", r)
    @test occursin("#### Random-number calls in code that writes data", r)
    @test occursin("**`code/build.do`** writes `data/firms.dta`", r)
    @test occursin("line 2: `gen ta = k * runiform(0.45, 0.60)`", r)
    disclosed = merge(base, Dict("imputation_statement" => Dict("status" => "present_some", "variables" => "ta", "evidence" => "README 4")))
    r2 = PackageScanner.render_provenance_report(disclosed)
    @test occursin("🟡 Starts from raw data, but 1 item(s)", r2)
    @test occursin("Check that the disclosure covers these draws", r2)
    r3 = PackageScanner.render_provenance_report(merge(base, Dict("rng_in_construction" => nothing)))
    @test !occursin("Random-number calls", r3)
end
