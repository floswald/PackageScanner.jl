@testsnippet StageAPIFixtures begin
    import PackageScanner: AbstractStageBackend, BackendCapabilities, BackendMetadata,
        StageRequest, StageResult, TokenUsage, ExecutionMetadata,
        capabilities, backend_metadata, execute_stage_impl

    struct FakeStageBackend <: AbstractStageBackend
        caps::BackendCapabilities
        metadata::BackendMetadata
        data::Dict{String,Any}
        failure::Union{String,Nothing}
    end

    capabilities(backend::FakeStageBackend) = backend.caps
    backend_metadata(backend::FakeStageBackend) = backend.metadata

    function execute_stage_impl(backend::FakeStageBackend, request::StageRequest)
        backend.failure === nothing || error(backend.failure)
        return StageResult(
            backend.data,
            TokenUsage(),
            missing,
            ExecutionMetadata(backend.metadata, request),
        )
    end

    function fake_stage_backend(data; caps=nothing, metadata=nothing, failure=nothing)
        if caps === nothing
            caps = BackendCapabilities(
                true, [:read, :glob, :grep],
                [:off, :minimal, :low, :medium, :high, :xhigh],
                true, true, true, true,
            )
        end
        if metadata === nothing
            metadata = BackendMetadata(1, "fake", "1", "fake/model")
        end
        return FakeStageBackend(caps, metadata, Dict{String,Any}(data), failure)
    end

    function fake_request(;
        schema=Dict{String,Any}("type" => "object"),
        roots=String[],
        tools=[:read],
        thinking=:medium,
    )
        return StageRequest(
            stage=:test,
            prompt="test prompt",
            schema=schema,
            roots=roots,
            tools=tools,
            thinking=thinking,
            timeout_seconds=5,
            max_cost_usd=nothing,
        )
    end

    function captured_error(f)
        try
            f()
            return nothing
        catch err
            return err
        end
    end
end

@testitem "StageRequest enforces read-only tools and positive budgets" setup = [StageAPIFixtures] begin
    using PackageScanner
    mktempdir() do dir
        request = StageRequest(
            stage=:claims_extraction,
            prompt="prompt",
            schema=Dict{String,Any}("type" => "object"),
            roots=[dir],
            tools=[:read],
            thinking=:medium,
            timeout_seconds=10,
            max_cost_usd=1.5,
        )
        @test request.roots == [dir]
        @test request.tools == [:read]
        @test request.max_cost_usd == 1.5
        @test !request.allow_auxiliary_models

        @test_throws ArgumentError StageRequest(
            stage=:test, prompt="prompt", schema=Dict{String,Any}(),
            roots=["relative"], tools=[:read],
        )
        @test_throws ArgumentError StageRequest(
            stage=:test, prompt="prompt", schema=Dict{String,Any}(),
            roots=String[], tools=[:write],
        )
        @test_throws ArgumentError StageRequest(
            stage=:test, prompt="prompt", schema=Dict{String,Any}(),
            roots=String[], tools=[:read], timeout_seconds=0,
        )
        @test_throws ArgumentError StageRequest(
            stage=:test, prompt="prompt", schema=Dict{String,Any}(),
            roots=String[], tools=[:read], max_cost_usd=-1,
        )
    end
end

@testitem "stage schema validation handles nested nullable fields and enums" setup = [StageAPIFixtures] begin
    using PackageScanner
    schema = Dict{String,Any}(
        "type" => "object",
        "properties" => Dict{String,Any}(
            "name" => Dict{String,Any}("type" => ["string", "null"]),
            "state" => Dict{String,Any}("type" => "string", "enum" => ["Matched", "Missing"]),
            "items" => Dict{String,Any}(
                "type" => "array",
                "items" => Dict{String,Any}("type" => "integer"),
            ),
        ),
        "required" => ["name", "state", "items"],
        "additionalProperties" => false,
    )
    valid = Dict{String,Any}("name" => nothing, "state" => "Matched", "items" => Any[1, 2])
    @test PackageScanner.validate_stage_data(valid, schema) === nothing

    @test_throws PackageScanner.StageSchemaError PackageScanner.validate_stage_data(
        Dict{String,Any}("name" => nothing, "state" => "Other", "items" => Any[1]), schema,
    )
    @test_throws PackageScanner.StageSchemaError PackageScanner.validate_stage_data(
        Dict{String,Any}("name" => nothing, "state" => "Matched", "items" => Any[1], "extra" => true), schema,
    )
    @test_throws PackageScanner.StageSchemaError PackageScanner.validate_stage_data(
        Dict{String,Any}("name" => nothing, "state" => "Matched"), schema,
    )
end

@testitem "stage schema validation fails closed on unsupported keywords" setup = [StageAPIFixtures] begin
    using PackageScanner
    @test_throws PackageScanner.StageSchemaError PackageScanner.validate_stage_data(
        "a@example.com",
        Dict{String,Any}("type" => "string", "format" => "email"),
    )
    @test_throws PackageScanner.StageSchemaError PackageScanner.validate_stage_data(
        "x",
        Dict{String,Any}("type" => "string", "\$ref" => "#/definitions/x"),
    )
    @test_throws PackageScanner.StageSchemaError PackageScanner.validate_stage_data(
        Any[1],
        Dict{String,Any}("type" => "array", "uniqueItems" => 1),
    )
    @test_throws PackageScanner.StageSchemaError PackageScanner.validate_stage_data(
        "x",
        Dict{String,Any}("anyOf" => Any[Dict{String,Any}("type" => "string")]),
    )
end

@testitem "execute_stage applies capability and result validation to every backend" setup = [StageAPIFixtures] begin
    using PackageScanner
    schema = Dict{String,Any}(
        "type" => "object",
        "properties" => Dict{String,Any}("value" => Dict{String,Any}("type" => "string")),
        "required" => ["value"],
    )
    request = fake_request(schema=schema)
    backend = fake_stage_backend(Dict{String,Any}("value" => "ok"))
    result = PackageScanner.execute_stage(backend, request)
    @test result.data["value"] == "ok"
    @test result.metadata.harness == "fake"
    @test result.metadata.model == "fake/model"
    @test result.usage.input_tokens === missing
    @test result.cost_usd === missing

    invalid = captured_error() do
        PackageScanner.execute_stage(fake_stage_backend(Dict{String,Any}("value" => 7)), request)
    end
    @test invalid isa PackageScanner.StageExecutionError
    @test invalid.kind == :invalid_output

    limited_caps = BackendCapabilities(true, [:glob], [:medium], true, true, true, true)
    limited = captured_error() do
        PackageScanner.execute_stage(fake_stage_backend(Dict{String,Any}(); caps=limited_caps), request)
    end
    @test limited isa PackageScanner.StageExecutionError
    @test limited.kind == :capability_mismatch

    no_aux_caps = BackendCapabilities(true, [:read], [:medium], true, true, false, true)
    no_aux = captured_error() do
        PackageScanner.execute_stage(fake_stage_backend(Dict{String,Any}(); caps=no_aux_caps), request)
    end
    @test no_aux isa PackageScanner.StageExecutionError
    @test no_aux.kind == :capability_mismatch

    wrong_version = fake_stage_backend(
        Dict{String,Any}();
        metadata=BackendMetadata(999, "fake", "1", "fake/model"),
    )
    version_error = captured_error() do
        PackageScanner.execute_stage(wrong_version, request)
    end
    @test version_error isa PackageScanner.StageExecutionError
    @test version_error.kind == :capability_mismatch
end

@testitem "stage execution errors do not expose backend exception text" setup = [StageAPIFixtures] begin
    using PackageScanner
    backend = fake_stage_backend(Dict{String,Any}(); failure="token=do-not-leak")
    err = captured_error() do
        PackageScanner.execute_stage(backend, fake_request())
    end
    @test err isa PackageScanner.StageExecutionError
    @test err.kind == :backend_failure
    @test !occursin("do-not-leak", sprint(showerror, err))
end
