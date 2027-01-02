@testsnippet StagePrototypeFixtures begin
    import PackageScanner: AbstractStageBackend, BackendCapabilities, BackendMetadata,
        StageRequest, StageResult, TokenUsage, ExecutionMetadata, STAGE_API_VERSION,
        capabilities, backend_metadata, execute_stage_impl

    mutable struct PrototypeBackend <: AbstractStageBackend
        data::Dict{String,Any}
        requests::Vector{StageRequest}
    end

    capabilities(::PrototypeBackend) = BackendCapabilities(
        true, [:read, :glob, :grep], [:medium], true, true, true, true,
    )
    backend_metadata(::PrototypeBackend) = BackendMetadata(
        STAGE_API_VERSION, "prototype", "test", "prototype/model",
    )

    function execute_stage_impl(backend::PrototypeBackend, request::StageRequest)
        push!(backend.requests, request)
        return StageResult(
            deepcopy(backend.data),
            TokenUsage(),
            missing,
            ExecutionMetadata(backend_metadata(backend), request),
        )
    end

    prototype_backend(data) = PrototypeBackend(Dict{String,Any}(data), StageRequest[])

    function prototype_error(f)
        try
            f()
            return nothing
        catch err
            return err
        end
    end

    function valid_crosscheck_data()
        return Dict{String,Any}(
            "verdicts" => [Dict{String,Any}(
                "claim_type" => "data_source",
                "claim_label" => "synthetic_source",
                "verdict" => "Matched",
                "rationale" => "synthetic fixture",
                "supporting_files" => String[],
            )],
            "orphan_code_files" => String[],
        )
    end

    function valid_provenance_data()
        return Dict{String,Any}(
            "inputs" => Any[],
            "sources_without_raw_input" => Any[],
            "imputation_statement" => Dict{String,Any}(
                "status" => "absent",
                "variables" => nothing,
                "evidence" => "synthetic fixture",
            ),
            "summary" => "synthetic fixture",
        )
    end
end

@testitem "crosscheck prototype preserves scope and empty-verdict guard" setup = [StagePrototypeFixtures] begin
    using PackageScanner, JSON
    mktempdir() do bundle
        write(joinpath(bundle, "claims.json"), JSON.json(Dict(
            "data_sources" => [Dict("name" => "synthetic_source")],
            "tables" => [],
            "figures" => [],
        )))
        request = PackageScanner.crosscheck_stage_request(bundle)
        @test request.stage == :crosscheck
        @test request.roots == [bundle]
        @test request.tools == [:read]
        @test occursin(bundle, request.prompt)

        backend = prototype_backend(valid_crosscheck_data())
        result = PackageScanner.run_stage_crosscheck(backend, bundle)
        @test result.data["verdicts"][1]["verdict"] == "Matched"
        @test length(backend.requests) == 1

        empty_backend = prototype_backend(Dict{String,Any}("verdicts" => [], "orphan_code_files" => []))
        err = prototype_error() do
            PackageScanner.run_stage_crosscheck(empty_backend, bundle)
        end
        @test err isa PackageScanner.StageExecutionError
        @test err.kind == :invalid_output
        @test occursin("no verdicts", err.message)
    end
end

@testitem "crosscheck prototype rejects malformed claims before dispatch" setup = [StagePrototypeFixtures] begin
    using PackageScanner, JSON
    mktempdir() do bundle
        backend = prototype_backend(valid_crosscheck_data())
        write(joinpath(bundle, "claims.json"), "[]")
        err = prototype_error() do
            PackageScanner.run_stage_crosscheck(backend, bundle)
        end
        @test err isa ArgumentError
        @test isempty(backend.requests)

        write(joinpath(bundle, "claims.json"), JSON.json(Dict("data_sources" => nothing)))
        err = prototype_error() do
            PackageScanner.run_stage_crosscheck(backend, bundle)
        end
        @test err isa ArgumentError
        @test isempty(backend.requests)
    end
end

@testitem "provenance prototype preserves guards RNG augmentation and cleanup" setup = [StagePrototypeFixtures] begin
    using PackageScanner, JSON
    mktempdir() do root
        pkg = joinpath(root, "pkg")
        gen = joinpath(root, "gen")
        mkpath(pkg)
        mkpath(gen)
        write(joinpath(gen, "data-lineage.md"), "| data/raw.csv | DERIVED | - | code/analysis.do |")
        write(joinpath(gen, "claims.json"), JSON.json(Dict("data_sources" => [])))

        backend = prototype_backend(valid_provenance_data())
        result = PackageScanner.run_stage_provenance(backend, pkg, gen)
        @test haskey(result.data, "rng_in_construction")
        @test length(backend.requests) == 1
        request = only(backend.requests)
        @test request.stage == :provenance
        @test request.tools == [:read, :glob, :grep]
        @test request.roots[2] == pkg
        @test !isdir(request.roots[1])

        write(joinpath(gen, "data-lineage.md"), "| data/raw.csv | ROOT | - | code/analysis.do |")
        empty_backend = prototype_backend(valid_provenance_data())
        err = prototype_error() do
            PackageScanner.run_stage_provenance(empty_backend, pkg, gen)
        end
        @test err isa PackageScanner.StageExecutionError
        @test err.kind == :invalid_output
        @test occursin("no inputs", err.message)
        @test !isdir(only(empty_backend.requests).roots[1])
    end
end

@testitem "omp prototype rejects auxiliary models before launching a process" setup = [StagePrototypeFixtures] begin
    using PackageScanner
    mktempdir() do dir
        marker = joinpath(dir, "launched")
        executable = joinpath(dir, "omp")
        write(executable, "#!/bin/sh\ntouch '$marker'\n")
        chmod(executable, 0o755)
        backend = PackageScanner.OmpBackend(executable=executable)
        request = PackageScanner.StageRequest(
            stage=:test,
            prompt="synthetic prompt",
            schema=Dict{String,Any}("type" => "object"),
            roots=String[],
            tools=[:read],
            thinking=:medium,
            timeout_seconds=5,
            max_cost_usd=nothing,
            allow_auxiliary_models=true,
        )
        err = prototype_error() do
            PackageScanner.execute_stage(backend, request)
        end
        @test err isa PackageScanner.StageExecutionError
        @test err.kind == :capability_mismatch
        @test !isfile(marker)
    end
end
