# Precheck Module
# Main orchestration function for package analysis

"""
    precheck_package(pkg_loc::String; pre_manifest=nothing)

Comprehensive check of a replication package in directory `pkg_loc`.

It is assumed that `pkg_loc` is descendant in a directory structure of this kind, 
i.e. what is implemented in https://github.com/JPE-Reproducibility/JPEtemplate

In this example, `pkg_loc = abspath(replication-package)`:

```
.
├── generated
├── images
├── LICENSE
├── replication-package
├── package-output-map.xlsx
├── README.md
└── TEMPLATE.qmd
```

# Arguments
- `pkg_loc`: Path to the replication package directory
- `pre_manifest`: Optional DataFrame containing pre-generated manifest (for selective extraction)

# Performs
1. File classification (code/data/docs)
2. File metadata analysis (sizes, checksums, duplicates)
3. Code line counting (via cloc)
4. File path analysis in code files
5. PII detection in data and code files
6. README analysis

All reports are written to `generated/` folder at the package root.

# Examples
```julia
# Regular workflow (extract and check everything)
precheck_package("replication-package")

# Large package workflow (selective extraction)
pkg_dir, manifest = prepare_package_for_precheck("large.zip")
precheck_package(pkg_dir, pre_manifest=manifest)
```
"""
function precheck_package(pkg_loc::String;
    pre_manifest::Union{Nothing,DataFrame}=nothing,
    no_data_scan = ["__MACOSX","renv"],
    no_code_scan = ["__MACOSX"],
    max_data_scan_gb::Float64=50.0,
    )

    pkg_root = joinpath(pkg_loc, "..")
    @info "Starting precheck of package $(basename(pkg_root))"

    out = joinpath(pkg_root, "generated")
    mkpath(out)

    # If selective extraction was used, write extraction summary
    if !isnothing(pre_manifest)
        @info "Package was selectively extracted - generating extraction summary"
        write_extraction_summary(pre_manifest, out)
    end

    # Make package manifest table
    @info "Generate package manifest: all files, sizes, md5 hash"
    generate_file_sizes_md5(pkg_loc, out, pre_manifest=pre_manifest)
    
    # Report invalid/illegal files if manifest has validity information
    if !isnothing(pre_manifest) && "is_valid_file" in names(pre_manifest)
        @info "Generating invalid files report"
        write_illegal_files_report(pre_manifest, out)
    end

    # Classify all files
    @info "Classify each file as code/data/docs"
    codefiles = classify_files(pkg_loc, "code", out, pre_manifest=pre_manifest)

    # Scan for exposed credentials before anything else touches these files
    @info "Scan code files for exposed secrets/credentials"
    secret_findings = scan_secrets(filter(x -> !any(contains.(x, no_code_scan)), codefiles))
    write_secrets_report(secret_findings, out)

    # Flag proprietary/hosted LLM API usage (reproducibility note, not a security issue)
    @info "Scan code files for LLM API usage"
    llm_findings = scan_llm_usage(filter(x -> !any(contains.(x, no_code_scan)), codefiles))
    write_llm_usage_report(llm_findings, out)

    datafiles = classify_files(pkg_loc, "data", out, pre_manifest=pre_manifest)
    docsfiles = classify_files(pkg_loc, "docs", out, pre_manifest=pre_manifest)

    # Cross-reference data files against code files (language-agnostic, static string search)
    @info "Cross-reference data files against code (data dependency audit)"
    data_refs = data_dependency_audit(datafiles, codefiles, out)

    # Read/write direction per data file, roots marked: input for the raw-data
    # provenance stage (see provenance.jl). Not a report-*.md: internal only,
    # never compiled into the author-facing report.
    @info "Map data lineage (which code reads vs. writes each data file)"
    write(joinpath(out, "data-lineage.md"), render_lineage(data_lineage(datafiles, codefiles; references = data_refs), pkg_loc))

    # Run cloc to get line counts
    @info "Running cloc for code statistics"
    try
        cloc = read(run(`cloc --md --quiet --out=$(joinpath(out, "report-cloc.md")) $pkg_loc`))
        @info "Printing cloc output"

        open(joinpath(out, "report-cloc.md")) do IO
            for i in eachline(IO)
                println(i)
            end
        end
    catch e
        @warn "cloc command failed or not available: $e"
        # Create a placeholder file
        open(joinpath(out, "report-cloc.md"), "w") do io
            println(io, "### Code Statistics\n")
            println(io, "⚠️ cloc command not available or failed to run.\n")
            println(io, "Install cloc for detailed code statistics: https://github.com/AlDanial/cloc")
        end
    end

    # Check file paths in code files
    @info "Parse code files and search for filepaths"
    file_paths(codefiles, out)

    # Scan for code quality / reproducibility issues
    @info "Scan code files for quality and reproducibility issues"
    cq_config = joinpath(pkgdir(PackageScanner), "config", "code_quality_patterns.toml")
    cq_findings = scan_code_quality(
        filter(x -> !any(contains.(x, no_code_scan)), codefiles),
        cq_config
    )
    write_code_quality_report(cq_findings, out)

    # Look for PII
    @info "Look for PII in data and code files"

    # don't filter stuff in hidden __MACOSX
    if !isnothing(no_code_scan)
        @info "not scanning code files with $no_code_scan in path"
    end
    if !isnothing(no_data_scan)
        @info "not scanning data files with $no_data_scan in path"
    end
    data_matches = scan_data_files(filter(x -> !any(contains.(x, no_data_scan)), datafiles),
                                   max_total_gb=max_data_scan_gb)
    code_matches = scan_code_files(filter(x -> !any(contains.(x, no_code_scan)), codefiles))
    write_pii_report(data_matches, code_matches, out, splitat = dirname(pkg_loc))

    @info "Precheck done. Reports written to $out"

end

# Testing and helper functions

"""
    create_example_package(at_root::String)

Create an example test package structure for testing purposes.
"""
function create_example_package(at_root::String)

    pkg = joinpath(at_root, "replication-package")
    mkpath(pkg)
    
    mkpath(joinpath(pkg, "data"))
    mkpath(joinpath(pkg, "code"))
    mkpath(joinpath(pkg, "output"))
    
    # Create data content
    ipath = joinpath(pkgdir(DataFrames), "docs", "src", "assets", "iris.csv")
    cp(ipath, joinpath(pkg, "data", "iris.csv"), force = true)

    # Create code content
    Pkg.generate(joinpath(pkg, "code", "Oswald.jl"))

    # Fill with more stuff
    open(joinpath(pkg, "code", "Oswald.jl", "src", "code.jl"), "w") do io
        println(io, "func2() = raw\"my/file/path\\\\mixed\"")
        println(io, "func3() = raw\"C:\\\\my\\\\file\"")
        println(io, "func4() = 1 + 1 + 14")
    end
    open(joinpath(pkg, "code", "Oswald.jl", "src", "code2.jl"), "w") do io
        println(io, "func4() = 1 + 1 + 14")
        println(io, "func4() = rand()")
        println(io, "func5() = raw\"X:\\\\my\"")
        println(io, "func6() = \"path/to/file\"")
        println(io, "func4() = 1 + 1 + 14")
    end

    open(joinpath(pkg, "code", "Makefile"), "w") do io 
        println(io, "default:")
    end

    # Create a readme
    open(joinpath(pkg, "README.md"), "w") do io
        println(io, "# Replication Package - TEST PACKAGE")
        println(io, "\nIn this package you will find code, data and output for the test package. Have fun! ✌️")
        println(io, "\nAs you can see, there is a lot of important info missing. Checkout [our readme](https://www.templatereadme.org) generator and our dedicated [website](https://jpedataeditor.github.io/) for more info.")
    end
    @info "Example package created at $pkg"

end
