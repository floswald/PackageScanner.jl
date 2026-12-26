const CQ_CONFIG = joinpath(pkgdir(PackageScanner), "config", "code_quality_patterns.toml")

# ---------------------------------------------------------------------------
# Rule 1: Missing random seed
# ---------------------------------------------------------------------------

@testitem "Rule1 - missing seed flagged in Stata" begin
    using PackageScanner
    cfg = joinpath(pkgdir(PackageScanner), "config", "code_quality_patterns.toml")
    dir = mktempdir()
    f = joinpath(dir, "analysis.do")
    open(f, "w") do io
        println(io, "bootstrap, reps(100): reg y x")
    end
    findings = PackageScanner.scan_code_quality([f], cfg)
    @test any(x -> x.rule == "missing_seed" && x.language == "stata" && x.risk_level == :critical, findings)
end

@testitem "Rule1 - seed present clears Stata finding" begin
    using PackageScanner
    cfg = joinpath(pkgdir(PackageScanner), "config", "code_quality_patterns.toml")
    dir = mktempdir()
    f = joinpath(dir, "analysis.do")
    open(f, "w") do io
        println(io, "set seed 42")
        println(io, "bootstrap, reps(100): reg y x")
    end
    findings = PackageScanner.scan_code_quality([f], cfg)
    @test !any(x -> x.rule == "missing_seed" && x.language == "stata", findings)
end

@testitem "Rule1 - missing seed flagged in R" begin
    using PackageScanner
    cfg = joinpath(pkgdir(PackageScanner), "config", "code_quality_patterns.toml")
    dir = mktempdir()
    f = joinpath(dir, "analysis.R")
    open(f, "w") do io
        println(io, "x <- rnorm(100)")
    end
    findings = PackageScanner.scan_code_quality([f], cfg)
    @test any(x -> x.rule == "missing_seed" && x.language == "r" && x.risk_level == :critical, findings)
end

@testitem "Rule1 - seed present clears R finding" begin
    using PackageScanner
    cfg = joinpath(pkgdir(PackageScanner), "config", "code_quality_patterns.toml")
    dir = mktempdir()
    f = joinpath(dir, "analysis.R")
    open(f, "w") do io
        println(io, "set.seed(123)")
        println(io, "x <- rnorm(100)")
    end
    findings = PackageScanner.scan_code_quality([f], cfg)
    @test !any(x -> x.rule == "missing_seed" && x.language == "r", findings)
end

@testitem "Rule1 - missing seed flagged in Python" begin
    using PackageScanner
    cfg = joinpath(pkgdir(PackageScanner), "config", "code_quality_patterns.toml")
    dir = mktempdir()
    f = joinpath(dir, "analysis.py")
    open(f, "w") do io
        println(io, "import numpy as np")
        println(io, "x = np.random.randn(100)")
    end
    findings = PackageScanner.scan_code_quality([f], cfg)
    @test any(x -> x.rule == "missing_seed" && x.language == "python" && x.risk_level == :critical, findings)
end

@testitem "Rule1 - seed present clears Python finding" begin
    using PackageScanner
    cfg = joinpath(pkgdir(PackageScanner), "config", "code_quality_patterns.toml")
    dir = mktempdir()
    f = joinpath(dir, "analysis.py")
    open(f, "w") do io
        println(io, "import numpy as np")
        println(io, "np.random.seed(0)")
        println(io, "x = np.random.randn(100)")
    end
    findings = PackageScanner.scan_code_quality([f], cfg)
    @test !any(x -> x.rule == "missing_seed" && x.language == "python", findings)
end

@testitem "Rule1 - missing seed flagged in Julia" begin
    using PackageScanner
    cfg = joinpath(pkgdir(PackageScanner), "config", "code_quality_patterns.toml")
    dir = mktempdir()
    f = joinpath(dir, "analysis.jl")
    open(f, "w") do io
        println(io, "x = rand(100)")
    end
    findings = PackageScanner.scan_code_quality([f], cfg)
    @test any(x -> x.rule == "missing_seed" && x.language == "julia" && x.risk_level == :critical, findings)
end

@testitem "Rule1 - seed present clears Julia finding" begin
    using PackageScanner
    cfg = joinpath(pkgdir(PackageScanner), "config", "code_quality_patterns.toml")
    dir = mktempdir()
    f = joinpath(dir, "analysis.jl")
    open(f, "w") do io
        println(io, "using Random")
        println(io, "Random.seed!(42)")
        println(io, "x = rand(100)")
    end
    findings = PackageScanner.scan_code_quality([f], cfg)
    @test !any(x -> x.rule == "missing_seed" && x.language == "julia", findings)
end

@testitem "Rule1 - no triggers means no seed finding" begin
    using PackageScanner
    cfg = joinpath(pkgdir(PackageScanner), "config", "code_quality_patterns.toml")
    dir = mktempdir()
    f = joinpath(dir, "clean.R")
    open(f, "w") do io
        println(io, "df <- read.csv('data.csv')")
        println(io, "summary(df)")
    end
    findings = PackageScanner.scan_code_quality([f], cfg)
    @test !any(x -> x.rule == "missing_seed", findings)
end

# ---------------------------------------------------------------------------
# Rule 2: Hardcoded absolute paths
# ---------------------------------------------------------------------------

@testitem "Rule2 - Unix home path flagged" begin
    using PackageScanner
    cfg = joinpath(pkgdir(PackageScanner), "config", "code_quality_patterns.toml")
    dir = mktempdir()
    f = joinpath(dir, "run.do")
    open(f, "w") do io
        println(io, raw"""use "/Users/alice/data/panel.dta" """)
    end
    findings = PackageScanner.scan_code_quality([f], cfg)
    @test any(x -> x.rule == "absolute_path" && x.risk_level == :critical, findings)
end

@testitem "Rule2 - Windows path flagged" begin
    using PackageScanner
    cfg = joinpath(pkgdir(PackageScanner), "config", "code_quality_patterns.toml")
    dir = mktempdir()
    f = joinpath(dir, "run.R")
    open(f, "w") do io
        println(io, raw"""df <- read.csv("C:\\Users\\bob\\data.csv")""")
    end
    findings = PackageScanner.scan_code_quality([f], cfg)
    @test any(x -> x.rule == "absolute_path" && x.risk_level == :critical, findings)
end

@testitem "Rule2 - relative path not flagged" begin
    using PackageScanner
    cfg = joinpath(pkgdir(PackageScanner), "config", "code_quality_patterns.toml")
    dir = mktempdir()
    f = joinpath(dir, "run.py")
    open(f, "w") do io
        println(io, """df = pd.read_csv("data/panel.csv")""")
    end
    findings = PackageScanner.scan_code_quality([f], cfg)
    @test !any(x -> x.rule == "absolute_path", findings)
end

@testitem "Rule2 - correct line number recorded" begin
    using PackageScanner
    cfg = joinpath(pkgdir(PackageScanner), "config", "code_quality_patterns.toml")
    dir = mktempdir()
    f = joinpath(dir, "run.R")
    open(f, "w") do io
        println(io, "library(dplyr)")
        println(io, raw"""df <- read.csv("/home/carol/data.csv")""")
        println(io, "summary(df)")
    end
    findings = PackageScanner.scan_code_quality([f], cfg)
    match = findfirst(x -> x.rule == "absolute_path", findings)
    @test !isnothing(match)
    @test findings[match].line_number == 2
end

# ---------------------------------------------------------------------------
# Rule 3: merge m:m
# ---------------------------------------------------------------------------

@testitem "Rule3 - merge m:m flagged in Stata" begin
    using PackageScanner
    cfg = joinpath(pkgdir(PackageScanner), "config", "code_quality_patterns.toml")
    dir = mktempdir()
    f = joinpath(dir, "build.do")
    open(f, "w") do io
        println(io, "merge m:m id using extra.dta")
    end
    findings = PackageScanner.scan_code_quality([f], cfg)
    @test any(x -> x.rule == "merge_mm" && x.risk_level == :critical, findings)
end

@testitem "Rule3 - merge 1:m not flagged" begin
    using PackageScanner
    cfg = joinpath(pkgdir(PackageScanner), "config", "code_quality_patterns.toml")
    dir = mktempdir()
    f = joinpath(dir, "build.do")
    open(f, "w") do io
        println(io, "merge 1:m id using extra.dta")
    end
    findings = PackageScanner.scan_code_quality([f], cfg)
    @test !any(x -> x.rule == "merge_mm", findings)
end

@testitem "Rule3 - merge m:m correct line number" begin
    using PackageScanner
    cfg = joinpath(pkgdir(PackageScanner), "config", "code_quality_patterns.toml")
    dir = mktempdir()
    f = joinpath(dir, "build.do")
    open(f, "w") do io
        println(io, "use master.dta, clear")
        println(io, "sort id")
        println(io, "merge m:m id using extra.dta")
    end
    findings = PackageScanner.scan_code_quality([f], cfg)
    m = findfirst(x -> x.rule == "merge_mm", findings)
    @test !isnothing(m)
    @test findings[m].line_number == 3
end

# ---------------------------------------------------------------------------
# Rule 4: Undocumented sample drops
# ---------------------------------------------------------------------------

@testitem "Rule4 - undocumented Stata drop flagged" begin
    using PackageScanner
    cfg = joinpath(pkgdir(PackageScanner), "config", "code_quality_patterns.toml")
    dir = mktempdir()
    f = joinpath(dir, "clean.do")
    open(f, "w") do io
        println(io, "use data.dta, clear")
        println(io, "drop if age < 0")
    end
    findings = PackageScanner.scan_code_quality([f], cfg)
    @test any(x -> x.rule == "undocumented_drop" && x.risk_level == :advisory, findings)
end

@testitem "Rule4 - commented Stata drop not flagged" begin
    using PackageScanner
    cfg = joinpath(pkgdir(PackageScanner), "config", "code_quality_patterns.toml")
    dir = mktempdir()
    f = joinpath(dir, "clean.do")
    open(f, "w") do io
        println(io, "use data.dta, clear")
        println(io, "* Remove implausible ages")
        println(io, "drop if age < 0")
    end
    findings = PackageScanner.scan_code_quality([f], cfg)
    @test !any(x -> x.rule == "undocumented_drop" && x.language == "stata", findings)
end

@testitem "Rule4 - undocumented R filter flagged" begin
    using PackageScanner
    cfg = joinpath(pkgdir(PackageScanner), "config", "code_quality_patterns.toml")
    dir = mktempdir()
    f = joinpath(dir, "clean.R")
    open(f, "w") do io
        println(io, "df <- read.csv('data.csv')")
        println(io, "df2 <- filter(df, age > 0)")
    end
    findings = PackageScanner.scan_code_quality([f], cfg)
    @test any(x -> x.rule == "undocumented_drop" && x.language == "r" && x.risk_level == :advisory, findings)
end

@testitem "Rule4 - commented R filter not flagged" begin
    using PackageScanner
    cfg = joinpath(pkgdir(PackageScanner), "config", "code_quality_patterns.toml")
    dir = mktempdir()
    f = joinpath(dir, "clean.R")
    open(f, "w") do io
        println(io, "df <- read.csv('data.csv')")
        println(io, "# keep only valid ages")
        println(io, "df2 <- filter(df, age > 0)")
    end
    findings = PackageScanner.scan_code_quality([f], cfg)
    @test !any(x -> x.rule == "undocumented_drop" && x.language == "r", findings)
end

@testitem "Rule4 - undocumented Python query flagged" begin
    using PackageScanner
    cfg = joinpath(pkgdir(PackageScanner), "config", "code_quality_patterns.toml")
    dir = mktempdir()
    f = joinpath(dir, "clean.py")
    open(f, "w") do io
        println(io, "df = pd.read_csv('data.csv')")
        println(io, "df2 = df.query('age > 0')")
    end
    findings = PackageScanner.scan_code_quality([f], cfg)
    @test any(x -> x.rule == "undocumented_drop" && x.language == "python" && x.risk_level == :advisory, findings)
end

# ---------------------------------------------------------------------------
# Rule 5: Merge without explicit join type
# ---------------------------------------------------------------------------

@testitem "Rule5 - R merge without all= flagged" begin
    using PackageScanner
    cfg = joinpath(pkgdir(PackageScanner), "config", "code_quality_patterns.toml")
    dir = mktempdir()
    f = joinpath(dir, "build.R")
    open(f, "w") do io
        println(io, "panel <- merge(left, right, by='id')")
    end
    findings = PackageScanner.scan_code_quality([f], cfg)
    @test any(x -> x.rule == "implicit_join" && x.language == "r" && x.risk_level == :advisory, findings)
end

@testitem "Rule5 - R merge with all.x= not flagged" begin
    using PackageScanner
    cfg = joinpath(pkgdir(PackageScanner), "config", "code_quality_patterns.toml")
    dir = mktempdir()
    f = joinpath(dir, "build.R")
    open(f, "w") do io
        println(io, "panel <- merge(left, right, by='id', all.x=TRUE)")
    end
    findings = PackageScanner.scan_code_quality([f], cfg)
    @test !any(x -> x.rule == "implicit_join" && x.language == "r", findings)
end

@testitem "Rule5 - Python merge without how= flagged" begin
    using PackageScanner
    cfg = joinpath(pkgdir(PackageScanner), "config", "code_quality_patterns.toml")
    dir = mktempdir()
    f = joinpath(dir, "build.py")
    open(f, "w") do io
        println(io, "panel = pd.merge(left, right, on='id')")
    end
    findings = PackageScanner.scan_code_quality([f], cfg)
    @test any(x -> x.rule == "implicit_join" && x.language == "python" && x.risk_level == :advisory, findings)
end

@testitem "Rule5 - Python merge with how= not flagged" begin
    using PackageScanner
    cfg = joinpath(pkgdir(PackageScanner), "config", "code_quality_patterns.toml")
    dir = mktempdir()
    f = joinpath(dir, "build.py")
    open(f, "w") do io
        println(io, "panel = pd.merge(left, right, on='id', how='left')")
    end
    findings = PackageScanner.scan_code_quality([f], cfg)
    @test !any(x -> x.rule == "implicit_join" && x.language == "python", findings)
end

# ---------------------------------------------------------------------------
# Report writing
# ---------------------------------------------------------------------------

@testitem "write_code_quality_report - empty findings" begin
    using PackageScanner
    out = mktempdir()
    PackageScanner.write_code_quality_report(PackageScanner.CodeQualityFinding[], out)
    content = read(joinpath(out, "report-code-quality.md"), String)
    @test occursin("No code quality issues", content)
end

@testitem "write_code_quality_report - findings appear in report" begin
    using PackageScanner
    cfg = joinpath(pkgdir(PackageScanner), "config", "code_quality_patterns.toml")
    out = mktempdir()
    dir = mktempdir()

    f = joinpath(dir, "build.do")
    open(f, "w") do io
        println(io, "merge m:m id using extra.dta")
    end

    findings = PackageScanner.scan_code_quality([f], cfg)
    PackageScanner.write_code_quality_report(findings, out)

    content = read(joinpath(out, "report-code-quality.md"), String)
    @test occursin("CRITICAL", content)
    @test occursin("merge_mm", content) || occursin("merge m:m", content)
end

@testitem "write_code_quality_report - splits to appendix when over threshold" begin
    using PackageScanner
    out = mktempdir()

    findings = [
        PackageScanner.CodeQualityFinding("merge_mm", :critical, "stata", "build$i.do", 1, "unsafe merge", "merge m:m id using x.dta")
        for i in 1:50
    ]

    PackageScanner.write_code_quality_report(findings, out; max_inline=40)

    main_content = read(joinpath(out, "report-code-quality.md"), String)
    @test occursin("too many to list inline", main_content)
    @test occursin("Appendix", main_content)
    @test occursin("| Stata | 50 | 0 |", main_content)
    @test !occursin("build1.do", main_content)

    appendix_path = joinpath(out, "report-code-quality-appendix.md")
    @test isfile(appendix_path)
    appendix_content = read(appendix_path, String)
    @test occursin("build1.do", appendix_content)
    @test occursin("build50.do", appendix_content)
end

@testitem "write_code_quality_report - appendix empty when under threshold" begin
    using PackageScanner
    out = mktempdir()

    findings = [
        PackageScanner.CodeQualityFinding("merge_mm", :critical, "stata", "build.do", 1, "unsafe merge", "merge m:m id using x.dta")
    ]

    PackageScanner.write_code_quality_report(findings, out; max_inline=40)

    # always created (even if empty) so a Quarto {{< include >}} never errors on a missing file
    appendix_path = joinpath(out, "report-code-quality-appendix.md")
    @test isfile(appendix_path)
    @test isempty(read(appendix_path, String))
end

@testitem "Rule1 - Stata random-number functions need a seed" begin
    using PackageScanner
    cfg = joinpath(pkgdir(PackageScanner), "config", "code_quality_patterns.toml")
    flagged(txt) = mktempdir() do d
        f = joinpath(d, "build.do")
        write(f, txt)
        any(x -> x.rule == "missing_seed", PackageScanner.scan_code_quality([f], cfg))
    end
    for call in ("runiform()", "runiform(0.45, 0.60)", "runiformint(1, 6)", "rnormal()", "rt(5)", "uniform()")
        @test flagged("gen x = $call\n")
        @test !flagged("set seed 42\ngen x = $call\n")
    end
    @test !flagged("gen x = sqrt(5)\ngen y = start(3)\nlocal t = invt(5, .9)\n")
end

@testitem "Rule1 - Python generator created with a seed counts as seeded" begin
    using PackageScanner
    cfg = joinpath(pkgdir(PackageScanner), "config", "code_quality_patterns.toml")
    flagged(gen) = mktempdir() do d
        f = joinpath(d, "sim.py")
        write(f, "import numpy as np\nrng = np.random.$gen\nx = rng.normal()\n")
        any(x -> x.rule == "missing_seed", PackageScanner.scan_code_quality([f], cfg))
    end
    for seeded in ("default_rng(1)", "default_rng(seed=1)", "default_rng(SEED)", "RandomState(0)")
        @test !flagged(seeded)
    end
    for unseeded in ("default_rng()", "default_rng( )", "default_rng(None)", "default_rng(seed=None)", "RandomState()")
        @test flagged(unseeded)
    end
end
