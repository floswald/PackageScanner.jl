@testitem "load_full_data - CSV reads all rows, no cap" begin
    using DataFrames
    tmpdir = mktempdir()
    csv_file = joinpath(tmpdir, "big.csv")

    open(csv_file, "w") do io
        println(io, "id,value")
        for i in 1:1500
            println(io, "$i,$(i * 2)")
        end
    end

    data = PackageScanner.load_full_data(csv_file)
    @test nrow(data) == 1500
end

@testitem "load_full_data - Brotli parquet reads all rows" begin
    using DataFrames
    data = PackageScanner.load_full_data(joinpath(@__DIR__, "data", "brotli.parquet"))
    @test data isa DataFrame
    @test size(data) == (50, 3)
end

@testitem "load_full_data - nonexistent CSV returns nothing" begin
    @test isnothing(PackageScanner.load_full_data("/nonexistent/file.csv"))
end

@testitem "load_full_data - stata file reads all rows, no cap" tags=[:skipci] begin
    using DataFrames
    dta = joinpath(@__DIR__, "data", "auto.dta")
    data = PackageScanner.load_full_data(dta)
    @test nrow(data) == 74  # full auto.dta has 74 rows; load_data_metadata caps at 1000 anyway here
end

@testitem "column_summary_stats - numeric column stats" begin
    tmpdir = mktempdir()
    csv_file = joinpath(tmpdir, "data.csv")
    open(csv_file, "w") do io
        println(io, "id,value")
        println(io, "1,10")
        println(io, "2,20")
        println(io, "3,30")
    end

    data = PackageScanner.load_full_data(csv_file)
    stats = PackageScanner.column_summary_stats(data)

    @test stats["value"]["n_total"] == 3
    @test stats["value"]["n"] == 3
    @test stats["value"]["n_unique"] == 3
    @test stats["value"]["mean"] == 20.0
    @test stats["value"]["min"] == 10
    @test stats["value"]["max"] == 30
end

@testitem "column_summary_stats - non-numeric column has missing stats" begin
    tmpdir = mktempdir()
    csv_file = joinpath(tmpdir, "data.csv")
    open(csv_file, "w") do io
        println(io, "name,value")
        println(io, "Alice,10")
        println(io, "Bob,20")
    end

    data = PackageScanner.load_full_data(csv_file)
    stats = PackageScanner.column_summary_stats(data)

    @test ismissing(stats["name"]["mean"])
    @test stats["name"]["n_unique"] == 2
    @test stats["value"]["mean"] == 15.0
end

@testitem "column_summary_stats - single value column has missing sd" begin
    tmpdir = mktempdir()
    csv_file = joinpath(tmpdir, "data.csv")
    open(csv_file, "w") do io
        println(io, "value")
        println(io, "42")
    end

    data = PackageScanner.load_full_data(csv_file)
    stats = PackageScanner.column_summary_stats(data)

    @test stats["value"]["n"] == 1
    @test ismissing(stats["value"]["sd"])
end

@testitem "column_summary_stats - unsupported type returns nothing" begin
    @test isnothing(PackageScanner.column_summary_stats(1.1))
    @test isnothing(PackageScanner.column_summary_stats(Any[1, 2, 3]))
end

@testitem "n_duplicate_rows - counts fully duplicated rows" begin
    using DataFrames
    df = DataFrame(a = [1, 1, 2, 3], b = ["x", "x", "y", "z"])
    @test PackageScanner.n_duplicate_rows(df) == 1
end

@testitem "n_duplicate_rows - no duplicates returns zero" begin
    using DataFrames
    df = DataFrame(a = [1, 2, 3], b = ["x", "y", "z"])
    @test PackageScanner.n_duplicate_rows(df) == 0
end

@testitem "n_near_duplicate_rows - copy-pasted row with changed id" begin
    using DataFrames
    df = DataFrame(id = [1, 2, 3], a = [10, 10, 20], b = ["x", "x", "y"])
    @test PackageScanner.n_duplicate_rows(df) == 0
    @test PackageScanner.n_near_duplicate_rows(df; ignore_cols = ["id"]) == 1
end

@testitem "n_near_duplicate_rows - no ignore_cols behaves like n_duplicate_rows" begin
    using DataFrames
    df = DataFrame(a = [1, 1, 2], b = ["x", "x", "y"])
    @test PackageScanner.n_near_duplicate_rows(df) == PackageScanner.n_duplicate_rows(df)
end

@testitem "decimal_places - counts digits after the decimal point" begin
    @test PackageScanner.decimal_places("6.830") == 3
    @test PackageScanner.decimal_places("7") == 0
    @test PackageScanner.decimal_places("-3.1") == 1
end

@testitem "grim_consistent - consistent mean for integer-granularity data" begin
    # sum = 37 over n = 10 -> mean = 3.7 exactly
    @test PackageScanner.grim_consistent("3.7", 10) == true
end

@testitem "grim_consistent - inconsistent mean for integer-granularity data" begin
    # n = 10: nearest achievable means are 3.7 (sum 37) and 3.8 (sum 38); 3.75 is neither
    @test PackageScanner.grim_consistent("3.75", 10) == false
end

@testitem "grim_consistent - missing for invalid input" begin
    @test ismissing(PackageScanner.grim_consistent("3.7", 0))
    @test ismissing(PackageScanner.grim_consistent("not a number", 10))
end

@testitem "reconcile_n - match within tolerance" begin
    rec = PackageScanner.reconcile_n(1000, 1005; tol_frac = 0.02)
    @test rec.match == true
    @test rec.abs_diff == 5
end

@testitem "reconcile_n - mismatch beyond tolerance" begin
    rec = PackageScanner.reconcile_n(1000, 1500; tol_frac = 0.02)
    @test rec.match == false
end

@testitem "reconcile_n - missing propagates" begin
    @test ismissing(PackageScanner.reconcile_n(missing, 100))
    @test ismissing(PackageScanner.reconcile_n(100, nothing))
end

@testitem "reconcile_stat - match within tolerance" begin
    rec = PackageScanner.reconcile_stat("20.0", 20.5; rel_tol = 0.05)
    @test rec.match == true
end

@testitem "reconcile_stat - mismatch beyond tolerance" begin
    rec = PackageScanner.reconcile_stat("20.0", 30.0; rel_tol = 0.05)
    @test rec.match == false
end

@testitem "reconcile_stat - unparseable or missing returns missing" begin
    @test ismissing(PackageScanner.reconcile_stat("n/a", 20.0))
    @test ismissing(PackageScanner.reconcile_stat(missing, 20.0))
    @test ismissing(PackageScanner.reconcile_stat("20.0", missing))
end

@testitem "terminal_digit_frequencies - counts last digits" begin
    counts = PackageScanner.terminal_digit_frequencies([10, 15, 20, 25, 23])
    @test counts[1] == 2  # digit 0: 10, 20
    @test counts[6] == 2  # digit 5: 15, 25
    @test counts[4] == 1  # digit 3: 23
end

@testitem "heaping_index - excess mass at 0/5 is positive" begin
    values = vcat(fill(10, 40), fill(15, 40), 1:20)  # heavy heaping at 0/5
    h = PackageScanner.heaping_index(values)
    @test h > 0
end

@testitem "heaping_index - uniform-ish last digits near zero" begin
    values = 0:99  # last digit uniform over 0-9
    h = PackageScanner.heaping_index(values)
    @test isapprox(h, 0.0; atol = 0.01)
end

@testitem "heaping_index - empty input returns missing" begin
    @test ismissing(PackageScanner.heaping_index(Int[]))
end

@testitem "standard_normal_cdf - sanity at known points" begin
    @test isapprox(PackageScanner.standard_normal_cdf(0.0), 0.5; atol = 1e-6)
    @test PackageScanner.standard_normal_cdf(3.0) > 0.99
    @test PackageScanner.standard_normal_cdf(-3.0) < 0.01
end

@testitem "chi_square_cdf_approx - monotonic increasing in x" begin
    @test PackageScanner.chi_square_cdf_approx(1.0, 5) < PackageScanner.chi_square_cdf_approx(10.0, 5)
    @test PackageScanner.chi_square_cdf_approx(0.0, 5) == 0.0
end

@testitem "chi_square_gof_normal - too few values returns missing" begin
    @test ismissing(PackageScanner.chi_square_gof_normal(1:10))
end

@testitem "chi_square_gof_normal - zero variance returns missing" begin
    @test ismissing(PackageScanner.chi_square_gof_normal(fill(5.0, 50)))
end

@testitem "chi_square_gof_normal - implausibly smooth quantile-matched data is flagged" begin
    # Construct data lying exactly on normal quantiles (classic "too smooth" fabrication
    # pattern) using the Winitzki erfinv approximation -- same idea as the motivating
    # Levy-tweet case (an implausibly clean normal grade distribution).
    function erfinv_approx(x::Float64)
        a = 0.147
        ln1mx2 = log(1 - x^2)
        term1 = 2 / (pi * a) + ln1mx2 / 2
        return sign(x) * sqrt(sqrt(term1^2 - ln1mx2 / a) - term1)
    end

    # n = 3000 (not trimmed): the untrimmed quantile grid is an exact empirical match
    # to a normal with the sample's own fitted mean/sd (unlike a trimmed grid, which
    # is a truncated normal and does NOT fit a normal well) -- and large n keeps even
    # the extreme equal-width tail bins above the chi-square rule-of-thumb expected
    # count of 5, which a smaller n (e.g. 300) would fail.
    n = 3000
    mu, sigma = 70.0, 10.0
    quantile_matched = [
        mu + sigma * sqrt(2) * erfinv_approx(2 * (i - 0.5) / n - 1)
        for i in 1:n
    ]

    result = PackageScanner.chi_square_gof_normal(quantile_matched)
    @test !ismissing(result)
    @test result.flag == true
    @test result.p_lower < 0.01
end

@testitem "reconcile_descriptive_stats - matched column reconciles n/mean/sd" begin
    column_stats = Dict(
        "Age" => Dict{String,Any}("n" => 100, "mean" => 30.0, "sd" => 5.0),
    )
    descriptive_stats = [
        Dict("variable" => "age", "subgroup" => nothing, "n" => 100, "mean" => "30.0", "sd" => "5.0", "min" => nothing, "max" => nothing),
    ]
    results = PackageScanner.reconcile_descriptive_stats(descriptive_stats, column_stats)
    @test length(results) == 1
    @test results[1]["status"] == "matched_column"
    @test results[1]["n"].match == true
    @test results[1]["mean"].match == true
end

@testitem "reconcile_descriptive_stats - no matching column reported, not dropped" begin
    column_stats = Dict("Age" => Dict{String,Any}("n" => 100, "mean" => 30.0, "sd" => 5.0))
    descriptive_stats = [
        Dict("variable" => "income", "subgroup" => nothing, "n" => 100, "mean" => "5.0", "sd" => "1.0", "min" => nothing, "max" => nothing),
    ]
    results = PackageScanner.reconcile_descriptive_stats(descriptive_stats, column_stats)
    @test results[1]["status"] == "no_matching_column"
end

@testitem "reconcile_descriptive_stats - subgroup rows are skipped" begin
    column_stats = Dict("Age" => Dict{String,Any}("n" => 100, "mean" => 30.0, "sd" => 5.0))
    descriptive_stats = [
        Dict("variable" => "age", "subgroup" => "male", "n" => 50, "mean" => "31.0", "sd" => "5.0", "min" => nothing, "max" => nothing),
    ]
    results = PackageScanner.reconcile_descriptive_stats(descriptive_stats, column_stats)
    @test isempty(results)
end

@testitem "reconcile_table_ns - finds closest matching file" begin
    tables = [Dict("label" => "Table 1", "n" => 1000)]
    file_row_counts = Dict("a.csv" => 998, "b.csv" => 50)
    results = PackageScanner.reconcile_table_ns(tables, file_row_counts)
    @test length(results) == 1
    @test results[1]["closest_file"] == "a.csv"
    @test results[1]["reconciliation"].match == true
end

@testitem "reconcile_table_ns - tables with no claimed n are skipped" begin
    tables = [Dict("label" => "Table 1", "n" => nothing)]
    results = PackageScanner.reconcile_table_ns(tables, Dict("a.csv" => 100))
    @test isempty(results)
end

@testitem "data_plausibility_audit - end to end writes report with reconciliation" begin
    tmpdir = mktempdir()
    csv_file = joinpath(tmpdir, "survey.csv")
    open(csv_file, "w") do io
        println(io, "id,age")
        for i in 1:100
            println(io, "$i,$(30 + (i % 10))")
        end
    end

    out = mktempdir()
    claims = Dict(
        "tables" => [Dict("label" => "Table 1", "n" => 100)],
        "descriptive_stats" => [
            Dict("variable" => "age", "subgroup" => nothing, "n" => 100, "mean" => nothing, "sd" => nothing, "min" => nothing, "max" => nothing),
        ],
    )

    results = PackageScanner.data_plausibility_audit([csv_file], out; claims = claims)
    @test results[csv_file]["status"] == "ok"
    @test results[csv_file]["n_rows"] == 100

    report_path = joinpath(out, "report-data-plausibility.md")
    @test isfile(report_path)
    content = read(report_path, String)
    @test occursin("Caveats", content)
    @test occursin("Table 1", content)
    @test occursin("age", content)
end

@testitem "data_plausibility_audit - errors if output dir missing" begin
    tmpdir = mktempdir()
    csv_file = joinpath(tmpdir, "data.csv")
    write(csv_file, "a\n1\n")
    @test_throws ErrorException PackageScanner.data_plausibility_audit([csv_file], joinpath(tmpdir, "nonexistent"))
end

@testitem "data_plausibility_audit - load failure recorded, not dropped" begin
    out = mktempdir()
    results = PackageScanner.data_plausibility_audit(["/nonexistent/file.csv"], out)
    @test results["/nonexistent/file.csv"]["status"] == "load_failed"
end

@testitem "excess_kurtosis - uniform near -1.2, normal near 0" begin
    using Random
    rng = Xoshiro(1)
    @test isapprox(PackageScanner.excess_kurtosis(rand(rng, 100_000)), -1.2; atol = 0.03)
    @test isapprox(PackageScanner.excess_kurtosis(randn(rng, 100_000)), 0.0; atol = 0.1)
end

@testitem "round_bound - finds the roundest value on the outer side" begin
    rb = PackageScanner.round_bound
    @test rb(0.030002, 1e-5, :lo) == (0.03, 1)
    @test rb(0.084999, 1e-5, :hi) == (0.085, 2)
    @test rb(2.0001, 2e-4, :lo) == (2.0, 1)
    @test rb(0.0, 1e-5, :lo) == (0.0, 1)
    # the round value must lie outside the sample: 0.03 is below 0.0300024
    @test rb(0.0300024, 1e-5, :hi)[2] > 2
    # 0.0317 is 3 significant digits, not 1 or 2
    @test rb(0.031701, 1e-5, :lo) == (0.0317, 3)
end

@testitem "uniform_on_round_bounds - flags runiform(.03, .085)" begin
    using Random
    x = 0.03 .+ 0.055 .* rand(Xoshiro(2), 20_000)
    r = PackageScanner.uniform_on_round_bounds(x)
    @test r.flag
    @test r.lo == 0.03 && r.hi == 0.085
    @test r.sig == 2
end

@testitem "uniform_on_round_bounds - uniform on non-round bounds is not flagged" begin
    using Random
    x = 0.0317 .+ (0.0862 - 0.0317) .* rand(Xoshiro(3), 20_000)
    r = PackageScanner.uniform_on_round_bounds(x)
    @test !isnothing(r)
    @test r.sig > 2
    @test !r.flag
end

@testitem "uniform_on_round_bounds - non-uniform shapes are not flagged" begin
    using Random
    rng = Xoshiro(4)
    @test isnothing(PackageScanner.uniform_on_round_bounds(exp.(randn(rng, 20_000))))   # lognormal
    @test isnothing(PackageScanner.uniform_on_round_bounds(5 .+ randn(rng, 20_000)))     # normal
    # bimodal at round bounds: kurtosis far from -1.2
    @test isnothing(PackageScanner.uniform_on_round_bounds(vcat(fill(0.1, 5000) .+ 1e-3rand(rng, 5000), fill(0.2, 5000) .- 1e-3rand(rng, 5000))))
end

@testitem "uniform_on_round_bounds - ids and years are skipped by the unique-share filter" begin
    # kurtosis of 1:n and of evenly spread years is about -1.2, bounds are round
    @test isnothing(PackageScanner.uniform_on_round_bounds(repeat(1:1000, 10)))
    @test isnothing(PackageScanner.uniform_on_round_bounds(repeat(1940:1950, 1000)))
    # a cross-section id 1:n is unique, flat and round-bounded: the integer filter drops it
    @test isnothing(PackageScanner.uniform_on_round_bounds(1:20_000))
end

@testitem "uniform_on_round_bounds - too few values or missings handled" begin
    using Random
    x = 0.1 .+ 0.1 .* rand(Xoshiro(5), 100)
    @test isnothing(PackageScanner.uniform_on_round_bounds(x))
    rng = Xoshiro(6)
    y = Union{Missing,Float64}[0.1 + 0.1rand(rng) for _ in 1:5000]
    y[1:100] .= missing
    r = PackageScanner.uniform_on_round_bounds(y)
    @test r.n == 4900 && r.flag
end

@testitem "uniform_columns / uniform_ratios - finds x = y * runiform(a, b)" begin
    using Random, DataFrames
    rng = Xoshiro(7)
    n = 20_000
    capital = exp.(16 .+ randn(rng, n))
    df = DataFrame(
        id = 1:n,
        capital = capital,
        current_assets = capital .* (0.1 .+ 0.1 .* rand(rng, n)),      # fabricated
        sales = capital .* exp.(0.3 .* randn(rng, n)),                  # genuine-looking
        share = 0.03 .+ 0.055 .* rand(rng, n),                          # fabricated column
    )
    ucols = PackageScanner.uniform_columns(df)
    @test collect(keys(ucols)) == ["share"]

    hits = PackageScanner.uniform_ratios(df; skip = collect(keys(ucols)))
    @test length(hits) == 1
    @test hits[1]["numerator"] == "current_assets"
    @test hits[1]["denominator"] == "capital"
    @test (hits[1]["lo"], hits[1]["hi"]) == (0.1, 0.2)
end

@testitem "uniform_ratios - flat columns (draws, ids) are not used as numerators" begin
    using Random, DataFrames
    rng = Xoshiro(8)
    n = 5_000
    df = DataFrame(share = 0.03 .+ 0.055 .* rand(rng, n),        # already a flat draw
                   cluster = Float64.(shuffle(rng, 1:n)),          # flat id
                   ln_x = 10 .+ 1e-6 .* randn(rng, n))             # near-constant denominator
    # share / ln_x and cluster / ln_x would both look uniform on round bounds
    @test isempty(PackageScanner.uniform_ratios(df))
end

@testitem "uniform_ratios - skip excludes named columns" begin
    using Random, DataFrames
    rng = Xoshiro(10)
    n = 5_000
    capital = exp.(16 .+ randn(rng, n))
    df = DataFrame(capital = capital, current_assets = capital .* (0.1 .+ 0.1 .* rand(rng, n)))
    @test length(PackageScanner.uniform_ratios(df)) == 1
    @test isempty(PackageScanner.uniform_ratios(df; skip = ["capital"]))
end

@testitem "uniform_ratios - rescaled twins are folded into one finding" begin
    using Random, DataFrames
    rng = Xoshiro(9)
    n = 10_000
    capital = exp.(16 .+ randn(rng, n))
    ca = capital .* (0.1 .+ 0.1 .* rand(rng, n))
    deflator = rand(rng, [10.7, 12.0, 18.5], n)
    df = DataFrame(capital = capital, current_assets = ca,
                   capital_book = capital ./ deflator, current_assets_book = ca ./ deflator)
    hits = PackageScanner.uniform_ratios(df)
    @test length(hits) == 1
    @test hits[1]["aliases"] == ["current_assets_book / capital_book"]
end

@testitem "render_uniform_section - lists hits, states blind spots, says none found" begin
    hit = Dict("status" => "ok",
        "uniform_columns" => Dict("share_x" =>
            (n = 40000, lo = 0.03, hi = 0.085, sig = 2, ks = 0.75, kurtosis = -1.2, flag = true)),
        "uniform_ratios" => [Dict{String,Any}("numerator" => "current_assets", "denominator" => "capital",
            "aliases" => ["current_assets_book / capital_book"], "n" => 100000, "lo" => 0.1, "hi" => 0.2,
            "sig" => 1, "ks" => 0.45, "kurtosis" => -1.2)])
    io = IOBuffer()
    PackageScanner.render_uniform_section(io, Dict("panel.dta" => hit))
    s = String(take!(io))
    @test occursin("`share_x` ~ U(0.03, 0.085)", s)
    @test occursin("`current_assets / capital` ~ U(0.1, 0.2)", s)
    @test occursin("same ratio as `current_assets_book / capital_book`", s)
    @test occursin("does **not** catch", s)
    @test occursin("treatment assignment", s)
    @test !occursin("None found.", s)

    io = IOBuffer()
    PackageScanner.render_uniform_section(io, Dict("clean.dta" => Dict("status" => "ok")))
    @test occursin("None found.", String(take!(io)))
end

@testitem "synthetic-draw screen - live fixture cases" tags=[:skipci, :fixtures] begin
    # Live cases are kept outside the repo: set JPE_FIXTURES to a folder holding
    # stage_e_cases.toml. Each [[case]] has `file` (relative to JPE_FIXTURES),
    # `columns` and `ratios` ("numerator / denominator"): the EXACT set of
    # findings expected, so a new false positive fails the test as surely as a
    # miss. Real packages and their findings stay out of this public repo.
    using TOML
    fixtures = get(ENV, "JPE_FIXTURES", "")
    spec = joinpath(fixtures, "stage_e_cases.toml")
    if isempty(fixtures) || !isfile(spec)
        @test_skip "JPE_FIXTURES/stage_e_cases.toml not found"
    else
        for case in TOML.parsefile(spec)["case"]
            data = PackageScanner.load_full_data(joinpath(fixtures, case["file"]))
            ucols = PackageScanner.uniform_columns(data)
            @test Set(keys(ucols)) == Set(case["columns"])
            hits = PackageScanner.uniform_ratios(data; skip = collect(keys(ucols)))
            @test Set("$(h["numerator"]) / $(h["denominator"])" for h in hits) == Set(case["ratios"])
        end
    end
end

@testitem "heaping_index / chi_square_gof_normal - NaN, Inf and huge values are skipped" begin
    using Random
    x = vcat([10.0, 15.0, 20.0, 23.0], [NaN, Inf, -Inf, 1e30])
    @test PackageScanner.terminal_digit_frequencies(x) == PackageScanner.terminal_digit_frequencies(x[1:4])
    @test !ismissing(PackageScanner.heaping_index(x))
    y = vcat(randn(Xoshiro(11), 500), [NaN, Inf])
    @test isequal(PackageScanner.chi_square_gof_normal(y), PackageScanner.chi_square_gof_normal(y[1:500]))
end

@testitem "subset_draws - draw applied to some rows only" begin
    using Random, DataFrames
    rng = Xoshiro(31)
    n = 12_000
    capital = exp.(16 .+ randn(rng, n))
    treated = rand(rng, 0:1, n)
    year = rand(rng, 1940:1945, n)
    draw = 0.1 .+ 0.05 .* rand(rng, n)
    df = DataFrame(
        capital = capital, treated = treated, arm = ifelse.(treated .== 1, "T", "C"), year = year,
        inventory = capital .* ifelse.(treated .== 0, draw, 0.12 .* exp.(0.3 .* randn(rng, n))),
        sales = capital .* exp.(0.3 .* randn(rng, n)),
        share = ifelse.(year .== 1941, 0.2 .+ 0.3 .* rand(rng, n), 0.35 .+ 0.1 .* randn(rng, n)),
    )
    df.inventory_usd = 2 .* df.inventory
    @test isempty(PackageScanner.uniform_columns(df))
    @test isempty(PackageScanner.uniform_ratios(df))

    res = PackageScanner.subset_draws(df)
    @test res.n_subsets == res.n_tested == 8     # treated (arm is the same split) and 6 years
    ratio = only(filter(h -> haskey(h, "numerator"), res.hits))
    @test (ratio["numerator"], ratio["denominator"], ratio["subset"]) == ("inventory", "capital", "treated = 0")
    @test (ratio["lo"], ratio["hi"], ratio["n"]) == (0.1, 0.15, count(==(0), treated))
    @test ratio["aliases"] == ["inventory_usd / capital"]
    col = only(filter(h -> haskey(h, "column"), res.hits))
    @test (col["column"], col["subset"], col["lo"], col["hi"]) == ("share", "year = 1941", 0.2, 0.5)

    io = IOBuffer()
    PackageScanner.render_uniform_section(io, Dict("p.dta" => Dict("status" => "ok", "subset_draws" => res.hits,
        "n_subsets" => 400, "n_subsets_tested" => 300)))
    s = String(take!(io))
    @test occursin("ratio `inventory / capital`, only where `treated = 0`, ~ U(0.1, 0.15)", s)
    @test occursin("only the 300 largest of 400 row subsets", s)
end

@testitem "round_bounds_chance - small only for round bounds on enough rows" begin
    chance(lo, hi, n) = PackageScanner.round_bounds_chance((lo = lo, hi = hi, n = n))
    limit = PackageScanner.SUBSET_MAX_BOUND_CHANCE
    @test chance(0.1, 0.15, 5_000) < limit
    @test chance(0.45, 0.6, 5_000) < limit
    @test chance(0.0003, 1.0, 12_000) < limit      # U(0, 1): the minimum is never exactly 0
    @test chance(-0.5, 0.5, 5_000) < limit
    @test chance(0.18, 0.66, 849) > limit          # any bounds match two digits this loosely
    @test chance(2.0, 7.0, 803) > limit
    @test chance(0.008, 1.0, 518) > limit          # one digit just below 1 means steps of 0.1, not 1
    @test chance(0.123456789, 0.2, 5_000) > 1e-4   # not round: only the other bound counts
end

@testitem "subset_draws - bins, whole-file findings and their rescaled copies are not reported" begin
    using Random, DataFrames
    rng = Xoshiro(32)
    n = 12_000
    # a bin cut from a smooth variable is nearly flat inside the bin
    income = 100 .* rand(rng, n) .^ 1.02
    binned = DataFrame(income = income .+ 1e-9, bin = floor.(Int, income ./ 20))
    @test PackageScanner.is_bin(binned.income, findall(==(2), binned.bin))
    @test isempty(PackageScanner.subset_draws(binned; columns = String[]).hits)

    # drawn for every row: reported once for the whole file, not again per year or deflated
    capital = exp.(16 .+ randn(rng, n))
    year = rand(rng, 1:4, n)
    df = DataFrame(capital = capital, year = year, assets = capital .* (0.1 .+ 0.1 .* rand(rng, n)))
    df.assets_real = df.assets ./ [1.0, 2.0, 2.5, 4.0][year]
    whole = PackageScanner.uniform_ratios(df)
    @test length(whole) == 1
    @test isempty(PackageScanner.subset_draws(df; ratios = whole).hits)

    # separate draws per group leave a gap between the groups: not a bin
    g = rand(rng, 0:1, n)
    gap = DataFrame(g = g, x = ifelse.(g .== 1, 0.5 .+ 0.1 .* rand(rng, n), 0.1 .+ 0.1 .* rand(rng, n)))
    @test [h["subset"] for h in PackageScanner.subset_draws(gap).hits] |> length == 1
    @test only(PackageScanner.subset_draws(gap).hits)["other_subsets"] |> length == 1

    # a numeric column without a single finite value
    gap.empty = fill(NaN, n)
    @test length(PackageScanner.subset_draws(gap).hits) == 1

    # too many levels, or groups too small: nothing to test
    @test isempty(PackageScanner.row_subsets(DataFrame(a = rand(rng, 1:50, n), b = [1; fill(2, n - 1)])))
end

@testitem "uniform_ratios - wide files are tested, sparse pairs in full" begin
    using Random, DataFrames
    rng = Xoshiro(12)
    n = 20_000   # longer than the first-pass sample
    df = DataFrame([Symbol("c$i") => exp.(randn(rng, n)) for i in 1:350])
    df.built = df.c7 .* (0.1 .+ 0.1 .* rand(rng, n))
    hit = only(PackageScanner.uniform_ratios(df))
    @test (hit["numerator"], hit["denominator"], hit["n"]) == ("built", "c7", n)
    @test (hit["lo"], hit["hi"]) == (0.1, 0.2)

    # the sample holds no complete rows: the pair must still be tested in full
    sparse = Vector{Union{Missing,Float64}}(missing, n)
    sparse[2:10:end] .= df.built[2:10:end]
    @test only(PackageScanner.uniform_ratios(DataFrame(x = df.c7, y = sparse)))["n"] == 2_000
end

@testitem "count_duplicate_rows - matches unique() and is fast on wide tables" begin
    using Random, DataFrames
    rng = Xoshiro(13)
    df = DataFrame(a = [1, 2, 1, 1, missing, missing], b = ["x", "y", "x", "z", "w", "w"], c = [1.0, 2.0, 1.0, 1.0, NaN, NaN])
    @test PackageScanner.count_duplicate_rows(df) == nrow(df) - nrow(unique(df)) == 2
    @test PackageScanner.n_near_duplicate_rows(df; ignore_cols = ["b"]) == nrow(df) - nrow(unique(df[:, [:a, :c]]))
    @test PackageScanner.count_duplicate_rows(DataFrame()) == 0
    wide = DataFrame(rand(rng, 1000, 2000), :auto)
    wide = vcat(wide, wide[1:5, :])
    t = @elapsed n = PackageScanner.count_duplicate_rows(wide)
    @test n == 5
    @test t < 30
end

@testitem "uniform_on_round_bounds - min-max scaled and rank variables are not flagged" begin
    using Random
    rng = Xoshiro(14)
    z = rand(rng, 5000)
    scaled = (z .- minimum(z)) ./ (maximum(z) - minimum(z))      # min-max scaling: hits 0 and 1
    r = PackageScanner.uniform_on_round_bounds(scaled)
    @test r.touches_bound && !r.flag
    ranks = ((1:5000) .- 0.5) ./ 5000                              # percentile ranks: a grid
    r2 = PackageScanner.uniform_on_round_bounds(shuffle(rng, collect(ranks)))
    @test r2.ks < 0.2 && !r2.flag
    # a genuine draw on the same bounds still flags
    r3 = PackageScanner.uniform_on_round_bounds(rand(rng, 5000))
    @test !r3.touches_bound && r3.flag
end

@testitem "stage_e_datafiles - tabular files only, exclusions, size skip" begin
    pkg = mktempdir()
    mkpath(joinpath(pkg, "data", "raw")); mkpath(joinpath(pkg, "__MACOSX")); mkpath(joinpath(pkg, "renv"))
    for f in ("data/a.csv", "data/raw/b.DTA", "data/c.parquet", "data/._a.csv", "data/d.zip",
              "data/e.json", "__MACOSX/f.csv", "renv/g.csv", "data/h.xlsx")
        write(joinpath(pkg, f), "x")
    end
    files, skipped = PackageScanner.stage_e_datafiles(pkg)
    @test relpath.(files, pkg) == ["data/a.csv", "data/c.parquet", "data/h.xlsx", "data/raw/b.DTA"]
    @test isempty(skipped)

    files, skipped = PackageScanner.stage_e_datafiles(pkg; no_data_scan = ["__MACOSX", "renv", "raw"])
    @test !any(occursin("raw", f) for f in files)

    # every file is 1 byte: a zero limit skips them all, with the reason
    files, skipped = PackageScanner.stage_e_datafiles(pkg; max_file_gb = 0)
    @test isempty(files)
    @test length(skipped) == 4
    @test all(startswith(r, "skipped: ") for r in values(skipped))
end

@testitem "run_data_plausibility - whole package, relative paths, claims, skipped files" begin
    using Random, CSV, DataFrames, JSON
    pkg = mktempdir()
    out = mktempdir()
    mkpath(joinpath(pkg, "data"))
    rng = Xoshiro(11)
    n = 2000
    CSV.write(joinpath(pkg, "data", "panel.csv"),
              DataFrame(id = 1:n, share = 0.03 .+ 0.055 .* rand(rng, n), y = randn(rng, n)))
    cp(joinpath(@__DIR__, "data", "brotli.parquet"), joinpath(pkg, "data", "small.parquet"))
    claims_path = joinpath(out, "claims.json")
    write(claims_path, JSON.json(Dict(
        "tables" => [Dict("label" => "Table 1", "n" => 2000)],
        "descriptive_stats" => [Dict("variable" => "y", "subgroup" => nothing, "n" => 2000,
                                     "mean" => "0.0", "sd" => "1.0", "min" => nothing, "max" => nothing)],
    )))

    res = PackageScanner.run_data_plausibility(pkg, out; claims_path = claims_path)
    @test Set(keys(res)) == Set(["data/panel.csv", "data/small.parquet"])
    @test res["data/panel.csv"]["status"] == "ok"
    @test haskey(res["data/panel.csv"]["uniform_columns"], "share")
    @test res["data/small.parquet"]["status"] == "ok"

    report = read(joinpath(out, "report-data-plausibility.md"), String)
    @test occursin("data/panel.csv", report)
    @test !occursin(pkg, report)          # no absolute runner paths
    @test occursin("Table 1", report)     # claims were read

    # size limit: files listed as skipped, not silently dropped
    out2 = mktempdir()
    res2 = PackageScanner.run_data_plausibility(pkg, out2; max_file_gb = 0)
    @test all(startswith(r["status"], "skipped: ") for r in values(res2))
    @test occursin("skipped: ", read(joinpath(out2, "report-data-plausibility.md"), String))
end

@testitem "run_data_plausibility - missing or broken claims.json is not fatal" begin
    using CSV, DataFrames
    pkg = mktempdir(); out = mktempdir()
    CSV.write(joinpath(pkg, "a.csv"), DataFrame(x = 1:10))
    @test haskey(PackageScanner.run_data_plausibility(pkg, out; claims_path = joinpath(out, "nope.json")), "a.csv")
    bad = joinpath(out, "claims.json"); write(bad, "{not json")
    res = @test_logs (:warn, r"could not parse") match_mode = :any PackageScanner.run_data_plausibility(pkg, out; claims_path = bad)
    @test haskey(res, "a.csv")
end

@testitem "rounded_additive_draws - published opera/song counts" begin
    # Extract of musical_compositions_1781_1820.dta from the public replication
    # package of doi:10.1086/710534 (also in doi:10.7910/DVN/NW08FK). Findings:
    # https://metascienceobservatory.org/scaling-forensic-metascience/findings/papers/10.1086--710534
    # The index columns (state1, cluster, year) are there as decoys.
    fixture = joinpath(@__DIR__, "data", "opera_music_counts.csv")
    pkg, out = mktempdir(), mktempdir()
    cp(fixture, joinpath(pkg, "music.csv"))
    res = PackageScanner.run_data_plausibility(pkg, out)["music.csv"]
    found = Set((h["column"], h["k"], h["base"], h["lo"], h["hi"]) for h in res["additive_draws"])
    @test found == Set([("songs", 2, "symphonies", 0, 10),
                        ("symphonies_new_grove", 1, "symphonies", 1, 3),
                        ("songs_new_grove", 1, "songs", 2, 4)])
    report = read(joinpath(out, "report-data-plausibility.md"), String)
    @test occursin("`music.csv` column `songs` = 2 × `symphonies` + round(U(0, 10)) (n = 320", report)
    @test occursin("`music.csv` column `songs_new_grove` = `songs` + round(U(2, 4))", report)
    @test !occursin("None found.\n", split(report, "#### Synthetic-Draw Signatures")[2])
end

@testitem "rounded_additive_draws - missing rows, look-alikes, wide files" begin
    using Random, DataFrames
    rng = Xoshiro(21)
    n = 2_000
    x = rand(rng, 0:40, n)
    add(d) = PackageScanner.rounded_additive_draws(DataFrame(x = x, y = d))
    hit = only(add(3 .* x .+ round.(Int, 5 .+ 15 .* rand(rng, n))))
    @test (hit["column"], hit["k"], hit["base"], hit["lo"], hit["hi"]) == ("y", 3, "x", 5, 20)

    y = Vector{Union{Missing,Int}}(x .+ round.(Int, 4 .* rand(rng, n)))
    y[1:7:end] .= missing
    @test only(add(y))["n"] == count(!ismissing, y)

    @test isempty(add(x .+ (rand(rng, n) .< 0.5)))                      # x plus a 0/1 dummy
    @test isempty(add(x .+ round.(Int, 3 .* randn(rng, n))))            # normal noise
    @test isempty(add(x .+ rand(rng, 0:4, n)))                          # ends as frequent as the middle
    @test isempty(add(x .+ round.(Int, x ./ 8)))                        # remainder depends on x
    @test isempty(add(rand(rng, 0:40, n)))                              # unrelated columns
    @test isempty(PackageScanner.rounded_additive_draws(
        DataFrame(year = repeat(1781:1820, 50), few = rand(rng, 0:2, n))))   # index minus a small count

    small = DataFrame(x = x[1:199], y = x[1:199] .+ round.(Int, 4 .* rand(rng, 199)))
    @test isempty(PackageScanner.rounded_additive_draws(small))

    # a few survey respondents repeated over 59 days: the remainder y - b is 0, 1, 2
    # in a 1:2:1 split and uncorrelated with b, but always 1 where b is 0
    person = DataFrame(b = [0, 0, 1, 1], y = [1, 1, 1, 3])
    panel = repeat(person, 59)
    @test PackageScanner.rounded_uniform_p([count(==(v), panel.y .- panel.b) for v in 0:2]) > 0.9
    @test isempty(PackageScanner.rounded_additive_draws(panel))

    # many columns, longer than the first-pass sample
    m = 20_000
    wide = DataFrame([Symbol("c$i") => rand(rng, 0:30, m) for i in 1:300])
    wide.built = 2 .* wide.c7 .+ round.(Int, 10 .* rand(rng, m))
    hit = only(PackageScanner.rounded_additive_draws(wide))
    @test (hit["column"], hit["k"], hit["base"], hit["n"]) == ("built", 2, "c7", m)

    # the sample holds almost no complete rows: the pair must still be tested in full
    sparse = Vector{Union{Missing,Int}}(missing, m)
    sparse[2:10:end] .= wide.built[2:10:end]
    @test only(PackageScanner.rounded_additive_draws(DataFrame(x = wide.c7, y = sparse)))["n"] == 2_000
end
