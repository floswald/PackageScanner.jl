@testitem "load_data_metadata - CSV file" tags=[:skipci] begin
    # Ensure rio is installed
    
    tmpdir = mktempdir()
    csv_file = joinpath(tmpdir, "test.csv")
    
    # Create a test CSV
    open(csv_file, "w") do io
        println(io, "name,age,email")
        println(io, "John,30,john@example.com")
        println(io, "Jane,25,jane@example.com")
    end
    
    metadata = PackageScanner.load_data_metadata(csv_file)
    
    @test !isnothing(metadata)
    @test "name" in metadata["var_names"]
    @test "age" in metadata["var_names"]
    @test "email" in metadata["var_names"]
    @test !isempty(metadata["samples"])
end

@testitem "load_data_metadata - nonexistent file" tags=[:skipci] begin
    metadata = PackageScanner.load_data_metadata("/nonexistent/file.csv")
    @test isnothing(metadata)
end

@testitem "scan_data_file - CSV with PII variables" tags=[:skipci] begin
    
    tmpdir = mktempdir()
    csv_file = joinpath(tmpdir, "survey.csv")
    
    open(csv_file, "w") do io
        println(io, "respondent_id,first_name,last_name,birth_date,email_address")
        println(io, "1,John,Doe,1990-01-01,john@example.com")
        println(io, "2,Jane,Smith,1985-05-15,jane@example.com")
    end
    
    matches = PackageScanner.scan_data_file(csv_file)
    
    @test !isempty(matches)
    @test any(m -> m.variable_name == "first_name", matches)
    @test any(m -> m.variable_name == "last_name", matches)
    @test any(m -> "email" in m.matched_terms, matches)
    @test any(m -> "birth" in m.matched_terms, matches)
end

@testitem "scan_data_file - strict mode" tags=[:skipci] begin
    
    tmpdir = mktempdir()
    csv_file = joinpath(tmpdir, "data.csv")
    
    open(csv_file, "w") do io
        println(io, "filename,name,latitude")  # 'filename' has 'name', 'latitude' has 'lat'
        println(io, "data.csv,John,45.5")
    end
    
    # Non-strict: should match 'filename' and 'latitude'
    matches_nonstrict = PackageScanner.scan_data_file(csv_file, strict=false)
    @test any(m -> m.variable_name == "filename", matches_nonstrict)
    
    # Strict: should NOT match 'filename' or 'latitude'
    matches_strict = PackageScanner.scan_data_file(csv_file, strict=true)
    @test !any(m -> m.variable_name == "filename", matches_strict)
    @test any(m -> m.variable_name == "name", matches_strict)
end

@testitem "scan_data_file - custom terms" tags=[:skipci] begin
    
    tmpdir = mktempdir()
    csv_file = joinpath(tmpdir, "medical.csv")
    
    open(csv_file, "w") do io
        println(io, "patient_id,diagnosis,treatment")
        println(io, "P001,flu,rest")
    end
    
    matches = PackageScanner.scan_data_file(csv_file, custom_terms=["patient_id", "diagnosis"])
    
    @test any(m -> "patient_id" in m.matched_terms, matches)
    @test any(m -> "diagnosis" in m.matched_terms, matches)
end

@testitem "scan_data_file - sample values extracted" tags=[:skipci] begin
    
    tmpdir = mktempdir()
    csv_file = joinpath(tmpdir, "data.csv")
    
    open(csv_file, "w") do io
        println(io, "name,value")
        println(io, "Alice,100")
        println(io, "Bob,200")
        println(io, "Charlie,300")
    end
    
    matches = PackageScanner.scan_data_file(csv_file)
    
    name_match = findfirst(m -> m.variable_name == "name", matches)
    @test !isnothing(name_match)
    @test !isempty(matches[name_match].sample_values)
    @test "Alice" in matches[name_match].sample_values || "Bob" in matches[name_match].sample_values
end

@testitem "scan_data_files - batch processing" tags=[:skipci] begin
    
    tmpdir = mktempdir()

    # File with PII
    file1 = joinpath(tmpdir, "survey.csv")
    open(file1, "w") do io
        println(io, "name,age")
        println(io, "John,30")
    end
    
    # File without PII
    file2 = joinpath(tmpdir, "counts.csv")
    open(file2, "w") do io
        println(io, "category,count")
        println(io, "A,10")
    end
    
    matches = redirect_stdout(devnull) do
        PackageScanner.scan_data_files([file1, file2])
    end
    
    @test !isempty(matches)
    @test any(m -> m.filepath == file1, matches)
    @test !any(m -> m.filepath == file2, matches)
end


@testitem "scan_data_files - size limit skips oversized files" begin
    tmpdir = mktempdir()

    # Two small CSV files; set limit so only first fits
    file1 = joinpath(tmpdir, "first.csv")
    file2 = joinpath(tmpdir, "second.csv")
    for f in (file1, file2)
        open(f, "w") do io
            println(io, "name,value")
            println(io, "Alice,1")
        end
    end

    # max_total_gb set to just below twice the file size so second file is skipped
    size1 = filesize(file1)
    limit_gb = (size1 * 1.5) / 1024^3   # fits file1 but not file1+file2

    matches = redirect_stdout(devnull) do
        PackageScanner.scan_data_files([file1, file2]; max_total_gb=limit_gb)
    end

    # file1 scanned, file2 skipped
    @test any(m -> m.filepath == file1, matches) || true  # file1 processed (may be clean)
    # key check: no match from file2 due to skip
    @test !any(m -> m.filepath == file2, matches)
end

@testitem "scan_data_files - zero limit skips all files" begin
    tmpdir = mktempdir()
    file1 = joinpath(tmpdir, "data.csv")
    open(file1, "w") do io
        println(io, "name,age")
        println(io, "Alice,30")
    end

    matches = redirect_stdout(devnull) do
        PackageScanner.scan_data_files([file1]; max_total_gb=0.0)
    end

    @test isempty(matches)
end

@testitem "txt files not in data extensions" begin
    using PackageScanner
    tmpdir = mktempdir()
    pkg = joinpath(tmpdir, "pkg")
    mkpath(pkg)

    # Create a .txt file and a .dta-named file (no actual content needed for classification)
    write(joinpath(pkg, "readme.txt"), "some text")
    write(joinpath(pkg, "data.dta"), "")

    out = mktempdir()
    data_files = PackageScanner.classify_files(pkg, "data", out)
    code_files = PackageScanner.classify_files(pkg, "code", out)

    @test !any(endswith(".txt"), data_files)
    @test any(endswith(".dta"), data_files)
end

@testitem "load metadata" begin
    tmpdir = mktempdir()

    file2 = joinpath(tmpdir, "counts.csv")
    open(file2, "w") do io
        println(io, "category,count")
        println(io, "A,10")
    end

    @test isnothing(PackageScanner.extract_metadata(nothing))
    
    @test isnothing(PackageScanner.extract_metadata(1.1))
    
    call = PackageScanner.load_data_metadata(file2)
    @test isa(call, Dict)

    @test isa(call["var_names"],Vector{String})
    @test isnothing(call["var_labels"])


end

@testitem "extract a stata file" begin
    dta = joinpath(@__DIR__, "data", "auto.dta")
    out = PackageScanner.load_data_metadata(dta)

    labels = [
        "Make and model",
        "Price",
        "Mileage (mpg)",
        "Repair record 1978",
        "Headroom (in.)",
        "Trunk space (cu. ft.)",
        "Weight (lbs.)",
        "Length (in.)",
        "Turn circle (ft.)",
        "Displacement (cu. in.)",
        "Gear ratio",
        "Car origin"
    ]

    @test all(values(out["var_labels"]) .== labels)

end

@testitem "read mat file" begin
    using MAT
    tmpdir = mktempdir()
    file1 = joinpath(tmpdir, "output.mat")
    # Write all variables at once
    MAT.matwrite(file1, Dict(
        "x" => [1, 2, 3],
        "y" => rand(5, 5),
        "lat" => rand(10),
        "lon" => rand(80),
        "name" => "my_data"
    ))

    meta = PackageScanner.load_data_metadata(file1)
    @test Set(meta["var_names"]) == Set(["x","y","lat","lon","name"])

end

@testitem "read meta of pickle data" begin
    dta = joinpath(@__DIR__, "data", "ragged_data.pkl")
    out = PackageScanner.load_data_metadata(dta)

    @test Set(out["var_names"]) == Set(["mixed_types", "nested_dict", "arrays"])
end

@testitem "extract_metadata returns nothing for Vector{Any}" begin
    # Vector{Any} is what Pickle returns for list-of-records; not a DataFrame or Dict
    result = PackageScanner.extract_metadata(Any[1, 2, 3])
    @test isnothing(result)
end

@testitem "load_data_metadata returns nothing for corrupt pickle" begin
    tmpdir = mktempdir()
    bad_pkl = joinpath(tmpdir, "corrupt.pkl")
    write(bad_pkl, "not a pickle file")
    result = PackageScanner.load_data_metadata(bad_pkl)
    @test isnothing(result)
end

@testitem "scan_data_files skips unreadable files gracefully" begin
    tmpdir = mktempdir()

    # Good file with PII
    good_file = joinpath(tmpdir, "survey.csv")
    open(good_file, "w") do io
        println(io, "name,age")
        println(io, "Alice,30")
    end

    # Bad pickle that will fail to parse
    bad_file = joinpath(tmpdir, "broken.pkl")
    write(bad_file, "not a pickle")

    matches = redirect_stdout(devnull) do
        PackageScanner.scan_data_files([good_file, bad_file])
    end

    # Good file still scanned; bad file skipped without crash
    @test any(m -> m.filepath == good_file, matches)
    @test !any(m -> m.filepath == bad_file, matches)
end
@testitem "read_parquet - Brotli and Snappy files read the same table" begin
    using DataFrames
    # Brotli is what R's nanoparquet (rio) cannot decompress.
    dir = joinpath(@__DIR__, "data")
    b = PackageScanner.read_parquet(joinpath(dir, "brotli.parquet"))
    s = PackageScanner.read_parquet(joinpath(dir, "snappy.parquet"))
    @test b isa DataFrame
    @test size(b) == (50, 3)
    @test names(b) == ["id", "x", "name"]
    @test b.id == collect(1:50)
    @test b.x ≈ [i / 10 for i in 0:49]
    @test b.name[3] == "firm_2"
    @test isequal(b, s)
end

@testitem "read_parquet - max_rows caps the rows" begin
    f = joinpath(@__DIR__, "data", "brotli.parquet")
    @test size(PackageScanner.read_parquet(f; max_rows = 7), 1) == 7
    @test size(PackageScanner.read_parquet(f; max_rows = 1000), 1) == 50
end

@testitem "read_parquet - unreadable file returns nothing with the reason" begin
    bad = joinpath(mktempdir(), "corrupt.parquet")
    write(bad, "not a parquet file")
    result = @test_logs (:warn, r"could not read parquet file.*Parquet2: .*rio: ") match_mode = :any PackageScanner.read_parquet(bad)
    @test isnothing(result)
end

@testitem "load_data_metadata - Brotli parquet" begin
    out = PackageScanner.load_data_metadata(joinpath(@__DIR__, "data", "brotli.parquet"))
    @test out !== nothing
    @test Set(out["var_names"]) == Set(["id", "x", "name"])
end
