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
        # bootstrap that saves draws nobody reads: an output, not construction
        write(joinpath(pkg, "data", "boot_results.dta"), "x")
        bootsave = joinpath(pkg, "code", "boot.do")
        write(bootsave, "use \"data/firms.dta\", clear\nset seed 2\nbootstrap, saving(\"data/boot_results.dta\"): regress y x\nsave \"data/boot_results.dta\", replace\n")
        datafiles = [joinpath(pkg, "data", f) for f in ("firms.dta", "raw.csv", "boot_results.dta")]
        lin = PackageScanner.data_lineage(datafiles, [build, boot, clean, bootsave])
        @test bootsave in lin[joinpath(pkg, "data", "boot_results.dta")].writers
        out = PackageScanner.rng_in_construction(lin, pkg)
        # analysis.do draws but writes nothing; clean.do writes but draws nothing;
        # boot.do draws and writes, but only a file no other script reads
        @test length(out) == 1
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
    @test sev(Dict("rng_in_construction" => f, "imputation_statement" => st("present_none"))) == "High"  # contradiction
    @test sev(Dict("rng_in_construction" => f, "imputation_statement" => st("absent"))) == "Medium"
    @test sev(Dict("rng_in_construction" => f, "imputation_statement" => st("present_some"))) == "Medium"
    @test sev(Dict("rng_in_construction" => f)) == "Medium"
    @test sev(Dict("rng_in_construction" => [], "imputation_statement" => st("absent"))) == "OK"
    @test sev(Dict("rng_in_construction" => nothing)) == "Medium"  # scan failed: not the same as clean
    @test sev(Dict{String,Any}()) == "OK"
end

@testitem "render_provenance_report - random-number calls section" begin
    using PackageScanner
    i = Dict("file" => "data/raw.csv", "in_package" => true, "classification" => "raw_cited",
             "source" => "BLS", "citation" => "doi:x", "evidence" => "README", "transcription" => nothing)
    f = [Dict("script" => "code/build.do", "writes" => ["data/firms.dta"],
              "calls" => [Dict("line" => 2, "code" => "gen ta = k * runiform(0.45, 0.60)")])]
    base = Dict("inputs" => [i], "sources_without_raw_input" => [], "summary" => "x", "rng_in_construction" => f,
                "imputation_statement" => Dict("status" => "present_none", "variables" => nothing, "evidence" => "README 4: no imputation"))
    r = PackageScanner.render_provenance_report(base)
    @test occursin("❌ 1 high-severity issue(s)", r)
    @test occursin("README states that no values are imputed or simulated", r)
    @test occursin("#### Random-number calls in code that writes data", r)
    @test occursin("**`code/build.do`** writes `data/firms.dta`", r)
    @test occursin("line 2: `gen ta = k * runiform(0.45, 0.60)`", r)
    disclosed = merge(base, Dict("imputation_statement" => Dict("status" => "present_some", "variables" => "ta", "evidence" => "README 4")))
    r2 = PackageScanner.render_provenance_report(disclosed)
    @test occursin("🟡 No high-severity issue, but 1 item(s) need review", r2)
    @test occursin("Check that the disclosure covers these draws", r2)
    silent = merge(base, Dict("imputation_statement" => Dict("status" => "absent", "variables" => nothing, "evidence" => "silent")))
    r4 = PackageScanner.render_provenance_report(silent)
    @test occursin("🟡 No high-severity issue, but 1 item(s) need review", r4)  # no transcribed input: silence alone is OK
    @test occursin("README says nothing about imputed or simulated values", r4)
    r3 = PackageScanner.render_provenance_report(merge(base, Dict("rng_in_construction" => nothing)))
    @test occursin("**Not checked:** the scan of the code failed", r3)
    @test occursin("🟡 No high-severity issue, but 1 item(s) need review", r3)
    old = PackageScanner.render_provenance_report(delete!(copy(base), "rng_in_construction"))
    @test !occursin("Random-number calls", old)   # result from before this check existed
end

@testitem "provenance_totals - per-input plus package-level, matches the verdict" begin
    using PackageScanner
    tr = Dict("archival_detail" => "partial", "redistribution" => "forbidden", "source_images" => "to_editor",
              "image_map" => "present", "gaps" => nothing)
    mk(c, t) = Dict{String,Any}("file" => "f", "in_package" => true, "source" => "v", "citation" => "v",
                                "evidence" => "v", "classification" => c, "transcription" => t)
    inputs = [mk("derived_no_upstream", nothing), mk("raw_generated", tr)]   # High; Medium (partial archive)
    f = [Dict("script" => "b.do", "writes" => ["x.dta"], "calls" => [Dict("line" => 1, "code" => "runiform()")])]
    res = Dict("inputs" => inputs, "sources_without_raw_input" => [Dict("source" => "CPS", "issue" => "i")],
               "imputation_statement" => Dict("status" => "absent", "variables" => nothing, "evidence" => "e"),
               "rng_in_construction" => f)
    t = PackageScanner.provenance_totals(res)
    @test t["High"] == 2           # derived input + unbacked source
    @test t["Medium"] == 3         # partial archive + imputation silent with transcribed input + rng lead
    @test t["imputation"] == "Medium" && t["rng"] == "Medium" && t["unbacked_sources"] == 1
    @test t["inputs"]["High"] == 1
    @test occursin("❌ 2 high-severity issue(s)", PackageScanner.render_provenance_report(merge(res, Dict("summary" => "s"))))
    old = Dict("inputs" => [Dict("classification" => "raw_cited")], "sources_without_raw_input" => [])
    @test PackageScanner.provenance_totals(old)["High"] == 0 && PackageScanner.provenance_totals(old)["Medium"] == 0
end

@testitem "rng_calls - Stata comment markers inside paths, strings and comments" begin
    using PackageScanner
    lines(txt) = mktempdir() do d
        p = joinpath(d, "a.do")
        write(p, txt)
        [x.line for x in PackageScanner.rng_calls(p)]
    end
    @test lines("// reads raw/*.csv\ngen x = runiform()\n") == [2]
    @test lines("* reads raw/*.csv\ngen x = runiform()\n") == [2]
    @test lines("local f : dir \"raw/*\" files \"*.csv\"\ngen x = runiform()\n") == [2]
    @test lines("copy \"http://a.org/b.csv\" x.csv\ngen x = runiform() // note\n") == [2]
    @test lines("di \"http://a.org\" runiform()\n") == [1]
    @test lines("/* a\nruniform()\n*/ gen x = runiform()\ngen /* runiform() */ y = 1\n") == [3]
    @test lines("gen x = 1 // runiform()\ngen y = /// runiform()\n  runiform()\n") == [3]
    @test lines("local cmd \"gen x = runiform()\"\n") == [1]
end

@testitem "rng_calls - value draws covered, resampling and seeds are not draws" begin
    using PackageScanner
    draws(name, txt) = mktempdir() do d
        p = joinpath(d, name)
        write(p, txt)
        [x.line for x in PackageScanner.rng_calls(p) if x.draw]
    end
    @test draws("a.do", "set seed 1\ngen a = rweibull(1,2)\ngen b = rlogistic()\nbsample\ngen c = rt(5)\n") == [2, 3, 5]
    @test draws("a.R", "set.seed(1)\nMASS::mvrnorm(5, 0, 1)\nrlogis(5)\nrweibull(5, 1)\nsample(1:10)\n") == [2, 3, 4]
    @test draws("a.m", "rng(1)\nnormrnd(0,1)\nunifrnd(0,1)\nrandperm(5)\n") == [2, 3]
    @test draws("a.jl", "Random.seed!(1)\nr = Xoshiro(1)\nrand(r)\n") == [3]
    @test draws("a.py", "import numpy as np\nnp.random.seed(1)\nnp.random.choice(x)\nnp.random.normal()\n") == [4]
    @test draws("b.py", "from random import seed, uniform as u, choice\nseed(1)\nu(0, 1)\nchoice(x)\nmodel.u(3)\n") == [3]
    @test draws("c.py", "from numpy.random import (normal, gamma)\nnormal(0, 1)\ngamma(2)\n") == [2, 3]
    @test isempty(draws("d.py", "from scipy.stats import uniform\nuniform(0, 1)\n"))
end

@testitem "scan_rng_construction - a seed without a draw is not a finding" begin
    using PackageScanner
    mktempdir() do pkg
        write(joinpath(pkg, "firms.dta"), "x")
        write(joinpath(pkg, "analysis.do"), "use \"firms.dta\", clear\nreg y x\n")
        build = joinpath(pkg, "build.do")
        write(build, "set seed 1\nsort id\nsave \"firms.dta\", replace\n")
        @test isempty(PackageScanner.scan_rng_construction(pkg))
        write(build, "set seed 1\ngen x = runiform()\nsave \"firms.dta\", replace\n")
        found = only(PackageScanner.scan_rng_construction(pkg))
        @test [c["line"] for c in found["calls"]] == [1, 2]   # the seed is listed as context
    end
end
