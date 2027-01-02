@testsnippet StageAPIFixtures begin
    import PackageScanner: AbstractStageBackend, BackendCapabilities, BackendMetadata,
        StageRequest, StageResult, TokenUsage, ExecutionMetadata,
        capabilities, backend_metadata, execute_stage_impl

    struct FakeStageBackend <: AbstractStageBackend
        caps::BackendCapabilities
        metadata::BackendMetadata
        data::Dict{String,Any}
        failure::Any
        usage::TokenUsage
        attempts::Int
    end

    capabilities(backend::FakeStageBackend) = backend.caps
    backend_metadata(backend::FakeStageBackend) = backend.metadata

    function execute_stage_impl(backend::FakeStageBackend, request::StageRequest)
        if backend.failure !== nothing
            backend.failure isa Exception && throw(backend.failure)
            error(backend.failure)
        end
        return StageResult(
            backend.data,
            backend.usage,
            missing,
            ExecutionMetadata(backend.metadata, request; attempts=backend.attempts),
        )
    end

    function fake_stage_backend(data; caps=nothing, metadata=nothing, failure=nothing, usage=TokenUsage(), attempts=1)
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
        return FakeStageBackend(caps, metadata, Dict{String,Any}(data), failure, usage, attempts)
    end

    struct BrokenMetadataBackend <: AbstractStageBackend end
    backend_metadata(::BrokenMetadataBackend) = error("token=metadata-do-not-leak")
    capabilities(::BrokenMetadataBackend) = error("capabilities must not be called")
    execute_stage_impl(::BrokenMetadataBackend, ::StageRequest) = error("execution must not be called")

    struct BrokenCapabilitiesBackend <: AbstractStageBackend end
    backend_metadata(::BrokenCapabilitiesBackend) = BackendMetadata(1, "fake", "1", "fake/model")
    capabilities(::BrokenCapabilitiesBackend) = error("token=capabilities-do-not-leak")
    execute_stage_impl(::BrokenCapabilitiesBackend, ::StageRequest) = error("execution must not be called")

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

    typed_failure = PackageScanner.StageExecutionError(
        :backend_failure, "fake", :test, "token=typed-do-not-leak"; retryable=true, exit_code=7,
    )
    typed_err = captured_error() do
        PackageScanner.execute_stage(fake_stage_backend(Dict{String,Any}(); failure=typed_failure), fake_request())
    end
    @test typed_err isa PackageScanner.StageExecutionError
    @test typed_err.kind == :backend_failure
    @test typed_err.retryable
    @test typed_err.exit_code == 7
    @test !occursin("typed-do-not-leak", sprint(showerror, typed_err))

    metadata_err = captured_error() do
        PackageScanner.execute_stage(BrokenMetadataBackend(), fake_request())
    end
    @test metadata_err isa PackageScanner.StageExecutionError
    @test metadata_err.kind == :backend_failure
    @test !occursin("metadata-do-not-leak", sprint(showerror, metadata_err))

    capabilities_err = captured_error() do
        PackageScanner.execute_stage(BrokenCapabilitiesBackend(), fake_request())
    end
    @test capabilities_err isa PackageScanner.StageExecutionError
    @test capabilities_err.kind == :backend_failure
    @test !occursin("capabilities-do-not-leak", sprint(showerror, capabilities_err))
end

@testitem "stage schema declarations are rejected before backend dispatch" setup = [StageAPIFixtures] begin
    using PackageScanner
    absent_property = Dict{String,Any}(
        "type" => "object",
        "properties" => Dict{String,Any}(
            "optional" => Dict{String,Any}("type" => "string", "format" => "email"),
        ),
    )
    err = captured_error() do
        PackageScanner.execute_stage(
            fake_stage_backend(Dict{String,Any}(); failure="backend must not launch"),
            fake_request(schema=absent_property),
        )
    end
    @test err isa PackageScanner.StageExecutionError
    @test err.kind == :invalid_request

    @test_throws PackageScanner.StageSchemaError PackageScanner.validate_stage_data(
        Any[],
        Dict{String,Any}("type" => "array", "items" => Dict{String,Any}("anyOf" => Any[Dict{String,Any}("type" => "string")])),
    )
    @test_throws PackageScanner.StageSchemaError PackageScanner.validate_stage_data(
        "x", Dict{String,Any}("type" => Any["string", 42]),
    )
    @test_throws PackageScanner.StageSchemaError PackageScanner.validate_stage_data(
        1, Dict{String,Any}("type" => "number", "minLength" => -1),
    )
end

@testitem "stage JSON validation rejects non-finite numbers and normalizes null equality" setup = [StageAPIFixtures] begin
    using PackageScanner
    schema = Dict{String,Any}(
        "type" => "object",
        "properties" => Dict{String,Any}("value" => Dict{String,Any}("type" => "number")),
    )
    for value in (NaN, Inf, -Inf)
        @test_throws PackageScanner.StageSchemaError PackageScanner.validate_stage_data(
            Dict{String,Any}("value" => value), schema,
        )
    end

    nullable_enum = Dict{String,Any}("type" => ["string", "null"], "enum" => Any["x", nothing])
    @test PackageScanner.validate_stage_data(missing, nullable_enum) === nothing
    @test_throws PackageScanner.StageSchemaError PackageScanner.validate_stage_data(
        Any[nothing, missing], Dict{String,Any}("type" => "array", "uniqueItems" => true),
    )
    @test PackageScanner.validate_stage_data(
        1, Dict{String,Any}("type" => "number", "enum" => Any[1.0]),
    ) === nothing
    @test_throws PackageScanner.StageSchemaError PackageScanner.validate_stage_data(
        true, Dict{String,Any}("enum" => Any[1]),
    )
    @test PackageScanner.validate_stage_data(
        Any[true, 1], Dict{String,Any}("type" => "array", "uniqueItems" => true),
    ) === nothing
    @test_throws PackageScanner.StageSchemaError PackageScanner.validate_stage_data(
        Any[true, true], Dict{String,Any}("type" => "array", "uniqueItems" => true),
    )

    secret_key = "token=extra-property-do-not-leak"
    err = captured_error() do
        PackageScanner.validate_stage_data(
            Dict{String,Any}(secret_key => "value"),
            Dict{String,Any}("type" => "object", "additionalProperties" => false),
        )
    end
    @test err isa PackageScanner.StageSchemaError
    @test !occursin("extra-property-do-not-leak", sprint(showerror, err))

    nested_err = captured_error() do
        PackageScanner.validate_stage_data(
            Dict{String,Any}(secret_key => 1),
            Dict{String,Any}(
                "type" => "object",
                "additionalProperties" => Dict{String,Any}("type" => "string"),
            ),
        )
    end
    @test nested_err isa PackageScanner.StageSchemaError
    @test !occursin("extra-property-do-not-leak", sprint(showerror, nested_err))
end

@testitem "stage requests isolate mutable inputs and reject negative usage" setup = [StageAPIFixtures] begin
    using PackageScanner
    mktempdir() do dir
        nested = Dict{String,Any}("type" => "string")
        schema = Dict{String,Any}("properties" => Dict{String,Any}("value" => nested))
        roots = [dir]
        tools = [:read]
        request = StageRequest(
            stage=:test, prompt="prompt", schema=schema, roots=roots, tools=tools,
        )
        push!(roots, dir)
        push!(tools, :write)
        nested["type"] = "integer"
        @test request.roots == [dir]
        @test request.tools == [:read]
        @test request.schema["properties"]["value"]["type"] == "string"
    end

    backend = fake_stage_backend(Dict{String,Any}(); usage=TokenUsage(input_tokens=-1))
    err = captured_error() do
        PackageScanner.execute_stage(backend, fake_request())
    end
    @test err isa PackageScanner.StageExecutionError
    @test err.kind == :invalid_output

    @test_throws ArgumentError BackendMetadata(1, "fake", "1", "")
    @test_throws ArgumentError BackendMetadata(1, "fake", "1", "unqualified")
end
