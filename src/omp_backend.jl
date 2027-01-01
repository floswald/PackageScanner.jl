# Prototype omp backend for the harness-neutral stage API.
#
# This file is additive: no existing Claude caller is changed. The command
# uses an isolated, untrusted-project, read-only headless configuration. It is
# not an OS sandbox; deployment must provide filesystem/network isolation for
# hostile replication packages.

struct OmpBackend <: AbstractStageBackend
    executable::String
    model::String
    profile::Union{String,Nothing}
    harness_version::String

    function OmpBackend(
        executable::String,
        model::String,
        profile::Union{String,Nothing},
        harness_version::String,
    )
        isempty(strip(executable)) && throw(ArgumentError("omp executable must not be empty"))
        model_parts = split(model, '/'; limit=2)
        (length(model_parts) == 2 && all(part -> !isempty(part), model_parts) && count(==('/'), model) == 1) ||
            throw(ArgumentError("omp model must be fully qualified as provider/model"))
        any(isspace, model) && throw(ArgumentError("omp model must not contain whitespace"))
        new(executable, model, profile, harness_version)
    end
end

function OmpBackend(;
    executable::AbstractString=something(Sys.which("omp"), "omp"),
    model::AbstractString="mistral/mistral-5-0-flash",
    profile::Union{AbstractString,Nothing}=nothing,
    harness_version::AbstractString="unknown",
)
    return OmpBackend(
        String(executable),
        String(model),
        profile === nothing ? nothing : String(profile),
        String(harness_version),
    )
end

function capabilities(::OmpBackend)
    return BackendCapabilities(
        true,
        [:read, :glob, :grep],
        [:off, :minimal, :low, :medium, :high, :xhigh],
        true,
        true,
        true,
        true,
    )
end

function backend_metadata(backend::OmpBackend)
    return BackendMetadata(STAGE_API_VERSION, "omp", backend.harness_version, backend.model)
end

"""
    build_omp_cmd(backend, request, schema_path, workdir)

Build the headless omp command without invoking a shell. `workdir` is an
empty temporary directory outside the scanned project. The prompt remains a
single argument, and no command or environment is included in later errors.
"""
function build_omp_cmd(
    backend::OmpBackend,
    request::StageRequest,
    schema_path::AbstractString,
    workdir::AbstractString,
)
    args = String[
        backend.executable,
        "-p",
        "--mode", "json",
        "--model", backend.model,
        "--thinking", string(request.thinking),
        "--output-schema", String(schema_path),
        "--output-schema-mode", "strict",
        "--max-time", string(max(1, ceil(Int, request.timeout_seconds))),
        "--no-title",
        "--no-session",
        "--untrusted-project",
        "--cwd", String(workdir),
        "--no-context-files",
        "--no-rules",
        "--no-skills",
        "--no-extensions",
        "--no-lsp",
        "--no-judge",
        "--no-spotlight",
        "--offline",
        "--approval-mode", "always-ask",
        "--no-tools",
    ]
    if !isempty(request.tools)
        push!(args, "--tools", join(string.(request.tools), ","))
    end
    if request.max_cost_usd !== nothing
        push!(args, "--max-cost", string(request.max_cost_usd))
    end
    if backend.profile !== nothing
        push!(args, "--profile", backend.profile)
    end
    for root in request.roots
        push!(args, "--add-dir", root)
    end
    push!(args, request.prompt)
    return Cmd(args)
end

function _omp_error(::OmpBackend, request::StageRequest, kind::Symbol, message::AbstractString; retryable::Bool=false, exit_code=nothing)
    return StageExecutionError(kind, "omp", request.stage, message; retryable=retryable, exit_code=exit_code)
end

# Keep error reports useful without copying credentials or arbitrary output
# into reports. In particular, never include the Cmd (which contains prompt
# text) or the child environment.
function _safe_omp_detail(stderr::AbstractString)
    isempty(strip(stderr)) && return "no stderr output"
    detail = replace(String(stderr), r"\r\n?" => "\n")
    detail = replace(detail, r"(?i)(api[_-]?key|token|authorization|secret)[^\n]*" => "[redacted]")
    detail = replace(detail, r"://[^\s]+@" => "://[redacted]@")
    return first(strip(detail), 2000)
end

function _run_omp_process(cmd::Cmd, timeout_s::Real, workdir::AbstractString)
    stdout_path = joinpath(workdir, "omp.stdout")
    stderr_path = joinpath(workdir, "omp.stderr")
    stdout_io = open(stdout_path, "w")
    stderr_io = open(stderr_path, "w")
    proc = nothing
    timer = nothing
    timed_out = Ref(false)
    try
        proc = open(pipeline(ignorestatus(cmd), stdin=devnull, stdout=stdout_io, stderr=stderr_io))
        timer = Timer(Float64(timeout_s)) do _
            if process_running(proc)
                timed_out[] = true
                kill(proc)
            end
        end
        wait(proc)
    finally
        timer === nothing || close(timer)
        close(stdout_io)
        close(stderr_io)
    end
    exit_code = proc.exitcode === nothing ? -1 : Int(proc.exitcode)
    return (
        exit_code=exit_code,
        stdout=read(stdout_path, String),
        stderr=read(stderr_path, String),
        timed_out=timed_out[],
    )
end

function _parse_omp_events(backend::OmpBackend, request::StageRequest, stdout::AbstractString)
    events = Any[]
    for (line_number, line) in enumerate(split(stdout, '\n'))
        isempty(strip(line)) && continue
        parsed = try
            JSON.parse(line)
        catch
            throw(_omp_error(backend, request, :invalid_output, "omp returned invalid JSON on output line $line_number"))
        end
        parsed isa AbstractDict || throw(_omp_error(backend, request, :invalid_output, "omp output line $line_number is not an object"))
        push!(events, parsed)
    end
    return events
end

function _assert_no_omp_fallback(backend::OmpBackend, request::StageRequest, events::Vector{Any})
    fallback_events = Set(["model_changed", "retry_fallback_applied", "retry_fallback_succeeded"])
    expected_provider, expected_model = split(backend.model, '/'; limit=2)
    for event in events
        event_type = get(event, "type", "")
        if event_type in fallback_events
            throw(_omp_error(backend, request, :capability_mismatch, "omp reported a model fallback or model change"))
        end
        event_type == "message_end" || continue
        message = get(event, "message", Dict{String,Any}())
        message isa AbstractDict && get(message, "role", "") == "assistant" || continue
        provider = get(message, "provider", nothing)
        model = get(message, "model", nothing)
        if provider !== nothing || model !== nothing
            provider == expected_provider && model == expected_model ||
                throw(_omp_error(backend, request, :capability_mismatch, "omp reported a different provider/model than requested"))
        end
    end
    return nothing
end

function _omp_yield_data(backend::OmpBackend, request::StageRequest, events::Vector{Any})
    for event in Iterators.reverse(events)
        get(event, "type", "") == "tool_execution_end" || continue
        get(event, "toolName", "") == "yield" || continue
        get(event, "isError", true) === false || continue
        result = get(event, "result", Dict{String,Any}())
        result isa AbstractDict || continue
        details = get(result, "details", Dict{String,Any}())
        details isa AbstractDict && get(details, "status", "") == "success" || continue
        data = get(details, "data", nothing)
        data isa AbstractDict || throw(_omp_error(backend, request, :invalid_output, "omp yield did not contain one structured object"))
        return Dict{String,Any}(data)
    end
    throw(_omp_error(backend, request, :invalid_output, "omp ended without a successful structured yield"))
end

# omp reports one usage object per assistant message. `turn_end` and
# `agent_end` repeat messages, so only message_end events are counted.
function _omp_usage_and_cost(events::Vector{Any})
    found_usage = false
    input_tokens = 0
    output_tokens = 0
    cached_input_tokens = 0
    total_tokens = 0
    input_known = true
    output_known = true
    cached_known = true
    total_known = true
    cost = 0.0
    cost_found = false
    cost_known = true
    seen_response_ids = Set{Any}()

    for event in events
        get(event, "type", "") == "message_end" || continue
        message = get(event, "message", Dict{String,Any}())
        message isa AbstractDict && get(message, "role", "") == "assistant" || continue
        response_id = get(message, "responseId", nothing)
        if response_id !== nothing
            response_id in seen_response_ids && continue
            push!(seen_response_ids, response_id)
        end
        usage = get(message, "usage", nothing)
        usage isa AbstractDict || continue
        found_usage = true

        value = get(usage, "input", nothing)
        if _is_json_integer(value)
            input_tokens += Int(value)
        else
            input_known = false
        end
        value = get(usage, "output", nothing)
        if _is_json_integer(value)
            output_tokens += Int(value)
        else
            output_known = false
        end
        value = get(usage, "cacheRead", nothing)
        if _is_json_integer(value)
            cached_input_tokens += Int(value)
        else
            cached_known = false
        end
        value = get(usage, "totalTokens", nothing)
        if _is_json_integer(value)
            total_tokens += Int(value)
        else
            total_known = false
        end

        usage_cost = get(usage, "cost", nothing)
        if usage_cost isa AbstractDict && haskey(usage_cost, "total")
            cost_found = true
            if _is_json_number(usage_cost["total"])
                cost += Float64(usage_cost["total"])
            else
                cost_known = false
            end
        else
            cost_known = false
        end
    end

    usage = found_usage ? TokenUsage(
        input_tokens=input_known ? input_tokens : missing,
        output_tokens=output_known ? output_tokens : missing,
        cached_input_tokens=cached_known ? cached_input_tokens : missing,
        total_tokens=total_known ? total_tokens : missing,
    ) : nothing
    total_cost = cost_found ? (cost_known ? cost : missing) : nothing
    return usage, total_cost
end

function execute_stage_impl(backend::OmpBackend, request::StageRequest)
    request.allow_auxiliary_models && throw(_omp_error(
        backend,
        request,
        :capability_mismatch,
        "the omp prototype does not permit auxiliary model calls",
    ))
    return mktempdir() do workdir
        schema_path = joinpath(workdir, "stage-schema.json")
        write(schema_path, JSON.json(request.schema))
        cmd = build_omp_cmd(backend, request, schema_path, workdir)
        completed = _run_omp_process(cmd, request.timeout_seconds, workdir)

        if completed.timed_out
            throw(_omp_error(backend, request, :timeout, "omp timed out after $(request.timeout_seconds) s and was killed"; retryable=true))
        end
        if completed.exit_code != 0
            kind = completed.exit_code == 2 ? :invalid_request :
                completed.exit_code == 3 ? :cost_limit :
                completed.exit_code == 4 ? :invalid_output : :backend_failure
            detail = _safe_omp_detail(completed.stderr)
            throw(_omp_error(
                backend,
                request,
                kind,
                "omp exited with status $(completed.exit_code): $detail";
                retryable=kind == :backend_failure,
                exit_code=completed.exit_code,
            ))
        end

        events = _parse_omp_events(backend, request, completed.stdout)
        _assert_no_omp_fallback(backend, request, events)
        data = _omp_yield_data(backend, request, events)
        usage, cost = _omp_usage_and_cost(events)
        metadata = ExecutionMetadata(backend_metadata(backend), request)
        return StageResult(
            data,
            usage === nothing ? TokenUsage() : usage,
            cost === nothing ? missing : cost,
            metadata,
        )
    end
end
