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
