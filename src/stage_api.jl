# Harness-neutral execution contract for JPE LLM stages.
#
# Backends implement `capabilities`, `backend_metadata`, and the internal
# `execute_stage_impl`. The public `execute_stage` wrapper is the only entry
# point: it validates requests and results for every backend.

const STAGE_API_VERSION = 1
const STAGE_READ_TOOLS = [:read, :glob, :grep]

abstract type AbstractStageBackend end

struct BackendCapabilities
    structured_output::Bool
    tools::Vector{Symbol}
    thinking_levels::Vector{Symbol}
    reports_usage::Bool
    reports_cost::Bool
    can_disable_auxiliary_models::Bool
    supports_roots::Bool
end

function _validate_provider_model(model::AbstractString)
    model_parts = split(model, '/'; limit=2)
    (length(model_parts) == 2 && all(part -> !isempty(part), model_parts) && count(==('/'), model) == 1) ||
        throw(ArgumentError("model must be fully qualified as provider/model"))
    any(isspace, model) && throw(ArgumentError("model must not contain whitespace"))
    return String(model)
end

struct BackendMetadata
    api_version::Int
    harness::String
    harness_version::String
    model::String

    function BackendMetadata(api_version::Int, harness::String, harness_version::String, model::String)
        isempty(strip(harness)) && throw(ArgumentError("backend harness must not be empty"))
        isempty(strip(harness_version)) && throw(ArgumentError("backend harness version must not be empty"))
        _validate_provider_model(model)
        new(api_version, harness, harness_version, model)
    end
end

struct StageRequest
    stage::Symbol
    prompt::String
    schema::Dict{String,Any}
    roots::Vector{String}
    tools::Vector{Symbol}
    thinking::Symbol
    timeout_seconds::Float64
    max_cost_usd::Union{Float64,Nothing}
    allow_auxiliary_models::Bool

    function StageRequest(
        stage::Symbol,
        prompt::String,
        schema::Dict{String,Any},
        roots::Vector{String},
        tools::Vector{Symbol},
        thinking::Symbol,
        timeout_seconds::Float64,
        max_cost_usd::Union{Float64,Nothing},
        allow_auxiliary_models::Bool,
    )
        isempty(strip(prompt)) && throw(ArgumentError("stage prompt must not be empty"))
        all(isabspath, roots) || throw(ArgumentError("stage roots must be absolute paths"))
        length(unique(roots)) == length(roots) || throw(ArgumentError("stage roots must be unique"))
        all(tool -> tool in STAGE_READ_TOOLS, tools) ||
            throw(ArgumentError("stage tools are limited to :read, :glob, and :grep"))
        length(unique(tools)) == length(tools) || throw(ArgumentError("stage tools must be unique"))
        isfinite(timeout_seconds) && timeout_seconds > 0 ||
            throw(ArgumentError("timeout_seconds must be finite and positive"))
        if max_cost_usd !== nothing
            isfinite(max_cost_usd) && max_cost_usd > 0 ||
                throw(ArgumentError("max_cost_usd must be finite and positive or nothing"))
        end
        # Do not let callers mutate validated request fields after construction.
        new(
            stage,
            prompt,
            deepcopy(schema),
            String[root for root in roots],
            Symbol[tool for tool in tools],
            thinking,
            timeout_seconds,
            max_cost_usd,
            allow_auxiliary_models,
        )
    end
end

function StageRequest(;
    stage::Symbol,
    prompt::AbstractString,
    schema::AbstractDict,
    roots=String[],
    tools=Symbol[],
    thinking::Symbol=:medium,
    timeout_seconds::Real=1200,
    max_cost_usd::Union{Real,Nothing}=nothing,
    allow_auxiliary_models::Bool=false,
)
    return StageRequest(
        stage,
        String(prompt),
        Dict{String,Any}(schema),
        String[root for root in roots],
        Symbol[tool for tool in tools],
        thinking,
        Float64(timeout_seconds),
        max_cost_usd === nothing ? nothing : Float64(max_cost_usd),
        allow_auxiliary_models,
    )
end

struct TokenUsage
    input_tokens::Union{Int,Missing}
    output_tokens::Union{Int,Missing}
    cached_input_tokens::Union{Int,Missing}
    total_tokens::Union{Int,Missing}
end

TokenUsage(;
    input_tokens=missing,
    output_tokens=missing,
    cached_input_tokens=missing,
    total_tokens=missing,
) = TokenUsage(input_tokens, output_tokens, cached_input_tokens, total_tokens)

struct ExecutionMetadata
    api_version::Int
    harness::String
    harness_version::String
    model::String
    thinking::Symbol
    tools::Vector{Symbol}
    attempts::Int
    auxiliary_models::Vector{String}
    prompt_sha256::String
    schema_sha256::String
end

struct StageResult
    data::Dict{String,Any}
    usage::TokenUsage
    cost_usd::Union{Float64,Missing}
    metadata::ExecutionMetadata
end

struct StageExecutionError <: Exception
    kind::Symbol
    backend::String
    stage::Symbol
    message::String
    retryable::Bool
    exit_code::Union{Int,Nothing}
end

function StageExecutionError(
    kind::Symbol,
    backend::AbstractString,
    stage::Symbol,
    message::AbstractString;
    retryable::Bool=false,
    exit_code=nothing,
)
    return StageExecutionError(
        kind,
        String(backend),
        stage,
        String(message),
        retryable,
        exit_code === nothing ? nothing : Int(exit_code),
    )
end

function Base.showerror(io::IO, err::StageExecutionError)
    print(io, "StageExecutionError(kind=$(err.kind), backend=$(err.backend), stage=$(err.stage)): $(err.message)")
    err.exit_code === nothing || print(io, " (exit $(err.exit_code))")
end

_stage_hash(value::AbstractString) = bytes2hex(SHA.sha256(String(value)))
_stage_hash(value::AbstractDict) = _stage_hash(JSON.json(value))

function ExecutionMetadata(backend::BackendMetadata, request::StageRequest; attempts::Int=1, auxiliary_models=String[])
    attempts >= 1 || throw(ArgumentError("attempts must be at least one"))
    return ExecutionMetadata(
        backend.api_version,
        backend.harness,
        backend.harness_version,
        backend.model,
        request.thinking,
        copy(request.tools),
        attempts,
        String[model for model in auxiliary_models],
        _stage_hash(request.prompt),
        _stage_hash(request.schema),
    )
end

# Required backend implementation points.
capabilities(::AbstractStageBackend) = error("backend must implement capabilities")
backend_metadata(::AbstractStageBackend) = error("backend must implement backend_metadata")
execute_stage_impl(::AbstractStageBackend, ::StageRequest) = error("backend must implement execute_stage_impl")

const _STAGE_ERROR_KINDS = Set([
    :authentication, :capability_mismatch, :timeout, :cost_limit,
    :invalid_request, :invalid_output, :tool_denied, :backend_failure,
])

function _request_error(backend::BackendMetadata, request::StageRequest, message::AbstractString)
    return StageExecutionError(:invalid_request, backend.harness, request.stage, message)
end

function _capability_error(backend::BackendMetadata, request::StageRequest, message::AbstractString)
    return StageExecutionError(:capability_mismatch, backend.harness, request.stage, message)
end

function _validate_stage_request(backend::AbstractStageBackend, request::StageRequest, metadata::BackendMetadata)
    metadata.api_version == STAGE_API_VERSION ||
        throw(_capability_error(metadata, request, "backend uses an unsupported stage API version"))
    try
        validate_stage_schema(request.schema)
    catch err
        err isa StageSchemaError && throw(_request_error(metadata, request, "invalid stage schema: $(err.message)"))
        rethrow()
    end
    caps = try
        capabilities(backend)
    catch err
        err isa InterruptException && rethrow()
        throw(StageExecutionError(
            :backend_failure,
            metadata.harness,
            request.stage,
            "backend capability discovery raised $(typeof(err))";
            retryable=true,
        ))
    end
    caps isa BackendCapabilities || throw(StageExecutionError(
        :backend_failure, metadata.harness, request.stage, "backend returned invalid capabilities"; retryable=true,
    ))
    caps.structured_output || throw(_capability_error(metadata, request, "backend does not support structured output"))
    all(tool -> tool in caps.tools, request.tools) ||
        throw(_capability_error(metadata, request, "backend does not support all requested tools"))
    request.thinking in caps.thinking_levels ||
        throw(_capability_error(metadata, request, "backend does not support thinking level $(request.thinking)"))
    isempty(request.roots) || caps.supports_roots ||
        throw(_capability_error(metadata, request, "backend does not support filesystem roots"))
    all(isdir, request.roots) || throw(_request_error(metadata, request, "every stage root must be an existing directory"))
    request.allow_auxiliary_models || caps.can_disable_auxiliary_models ||
        throw(_capability_error(metadata, request, "backend cannot disable auxiliary model calls"))
    return nothing
end

function _validate_stage_result(result, request::StageRequest, backend::BackendMetadata)
    result isa StageResult || throw(StageExecutionError(:invalid_output, backend.harness, request.stage, "backend returned a non-StageResult"))
    metadata = result.metadata
    metadata.api_version == backend.api_version ||
        throw(StageExecutionError(:invalid_output, backend.harness, request.stage, "result API version does not match backend"))
    metadata.harness == backend.harness && metadata.harness_version == backend.harness_version &&
        metadata.model == backend.model ||
        throw(StageExecutionError(:invalid_output, backend.harness, request.stage, "result backend identity does not match request"))
    metadata.thinking == request.thinking && metadata.tools == request.tools ||
        throw(StageExecutionError(:invalid_output, backend.harness, request.stage, "result execution settings do not match request"))
    metadata.prompt_sha256 == _stage_hash(request.prompt) &&
        metadata.schema_sha256 == _stage_hash(request.schema) ||
        throw(StageExecutionError(:invalid_output, backend.harness, request.stage, "result prompt/schema hashes do not match request"))
    metadata.attempts >= 1 ||
        throw(StageExecutionError(:invalid_output, backend.harness, request.stage, "result attempts must be positive"))
    for field in (:input_tokens, :output_tokens, :cached_input_tokens, :total_tokens)
        value = getfield(result.usage, field)
        if !ismissing(value) && value < 0
            throw(StageExecutionError(:invalid_output, backend.harness, request.stage, "result token usage must be non-negative or missing"))
        end
    end
    if !request.allow_auxiliary_models && !isempty(metadata.auxiliary_models)
        throw(StageExecutionError(:capability_mismatch, backend.harness, request.stage, "result used auxiliary models"))
    end
    if !ismissing(result.cost_usd) && (!isfinite(result.cost_usd) || result.cost_usd < 0)
        throw(StageExecutionError(:invalid_output, backend.harness, request.stage, "result cost must be non-negative and finite"))
    end
    validate_stage_data(result.data, request.schema)
    return nothing
end

function _metadata_for_request(backend::AbstractStageBackend, request::StageRequest)
    try
        metadata = backend_metadata(backend)
        metadata isa BackendMetadata || throw(ArgumentError("backend metadata has the wrong type"))
        return metadata
    catch err
        err isa InterruptException && rethrow()
        throw(StageExecutionError(
            :backend_failure,
            "unknown",
            request.stage,
            "backend metadata discovery raised $(typeof(err))";
            retryable=true,
        ))
    end
end

function _sanitize_backend_error(err, metadata::BackendMetadata, request::StageRequest)
    if err isa StageExecutionError
        kind = err.kind in _STAGE_ERROR_KINDS ? err.kind : :backend_failure
        return StageExecutionError(
            kind,
            metadata.harness,
            request.stage,
            "backend reported $kind";
            retryable=err.retryable,
            exit_code=err.exit_code,
        )
    elseif err isa StageSchemaError
        return StageExecutionError(:invalid_output, metadata.harness, request.stage, "backend returned schema-invalid output")
    end
    return StageExecutionError(
        :backend_failure,
        metadata.harness,
        request.stage,
        "backend raised $(typeof(err))";
        retryable=true,
    )
end

"""
    execute_stage(backend, request)

Execute one logical stage through the strict common boundary. Backend
implementations provide `execute_stage_impl`; callers should use this function
so request capabilities, result identity, and JSON Schema are always checked.
"""
function execute_stage(backend::AbstractStageBackend, request::StageRequest)
    metadata = _metadata_for_request(backend, request)
    try
        _validate_stage_request(backend, request, metadata)
    catch err
        err isa InterruptException && rethrow()
        err isa StageExecutionError && rethrow()
        throw(StageExecutionError(
            :backend_failure,
            metadata.harness,
            request.stage,
            "backend request validation raised $(typeof(err))";
            retryable=true,
        ))
    end
    result = try
        execute_stage_impl(backend, request)
    catch err
        err isa InterruptException && rethrow()
        throw(_sanitize_backend_error(err, metadata, request))
    end
    try
        _validate_stage_result(result, request, metadata)
    catch err
        err isa InterruptException && rethrow()
        err isa StageExecutionError && rethrow()
        err isa StageSchemaError && throw(StageExecutionError(:invalid_output, metadata.harness, request.stage, sprint(showerror, err)))
        throw(StageExecutionError(:invalid_output, metadata.harness, request.stage, "backend result validation raised $(typeof(err))"))
    end
    return result
end
