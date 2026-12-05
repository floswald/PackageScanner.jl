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
