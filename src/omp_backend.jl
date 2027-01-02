# Prototype omp backend for the harness-neutral stage API.
#
# This file is additive: no existing Claude caller is changed. The command
# uses an isolated, untrusted-project, read-only headless configuration. It is
# not an OS sandbox or network firewall; deployment must provide
# filesystem/network isolation for hostile replication packages. In particular,
# omp's `--offline` only restricts auxiliary calls to the active provider.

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
        _validate_provider_model(model)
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
empty temporary directory outside the scanned project. The prompt is sent over
stdin by `_run_omp_process`, not exposed in argv or interpreted as a command.
No command or environment is included in later errors.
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
        "--smol", backend.model,
        "--slow", backend.model,
        "--plan", backend.model,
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
        "--no-pty",
        "--no-judge",
        "--no-spotlight",
        "--no-prewalk",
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
    return Cmd(args)
end

function _omp_error(::OmpBackend, request::StageRequest, kind::Symbol, message::AbstractString; retryable::Bool=false, exit_code=nothing)
    return StageExecutionError(kind, "omp", request.stage, message; retryable=retryable, exit_code=exit_code)
end

# Keep error reports useful without copying credentials or arbitrary output
# into reports. In particular, never include the Cmd or the child environment.
function _safe_omp_detail(stderr::AbstractString)
    isempty(strip(stderr)) && return "no stderr output"
    # Do not try to enumerate every credential format or copy package text into
    # an exception. The raw stream remains only in the temporary workdir.
    return "stderr suppressed to protect credentials and package contents"
end

function _omp_failure_kind(exit_code::Int, stderr::AbstractString)
    exit_code == 2 && return :invalid_request
    exit_code == 3 && return :cost_limit
    exit_code == 4 && return :invalid_output
    text = String(stderr)
    occursin(r"(?i)(max-time|timed?\s*out|timeout|deadline)", text) && return :timeout
    occursin(r"(?i)(authentication|unauthorized|invalid[^\n]*(api[_ -]?key|token)|no (model|credential)|credential|login|api[_ -]?key)", text) && return :authentication
    occursin(r"(?i)(permission|approval|denied|refused|not allowed)", text) && return :tool_denied
    return :backend_failure
end

# Start a dedicated process group on Unix and SIGKILL the whole group. This is
# deliberately immediate: an ephemeral stage must not trust a child to shut
# down gracefully, and a child ignoring SIGTERM must not defeat the deadline.
function _kill_omp_process(proc, process_group)
    proc === nothing && return nothing
    if Sys.isunix() && process_group !== nothing
        try
            status = ccall(:kill, Cint, (Cint, Cint), -Cint(process_group), Base.SIGKILL)
            status == 0 && return nothing
        catch
            # Fall back to signaling the direct child below.
        end
    end
    if process_running(proc)
        try
            kill(proc, Base.SIGKILL)
        catch
            # Preserve the original execution error during best-effort cleanup.
        end
    end
    return nothing
end

function _run_omp_process(cmd::Cmd, timeout_s::Real, workdir::AbstractString, prompt::AbstractString)
    stdout_path = joinpath(workdir, "omp.stdout")
    stderr_path = joinpath(workdir, "omp.stderr")
    stdin_io = IOBuffer(String(prompt))
    stdout_io = nothing
    stderr_io = nothing
    proc = nothing
    process_group = Ref{Union{Int,Nothing}}(nothing)
    timer = nothing
    timed_out = Threads.Atomic{Bool}(false)
    completed = false
    try
        stdout_io = open(stdout_path, "w")
        stderr_io = open(stderr_path, "w")
        launch_cmd = Cmd(cmd; ignorestatus=true, detach=Sys.isunix())
        proc = open(pipeline(launch_cmd, stdin=stdin_io, stdout=stdout_io, stderr=stderr_io))
        if Sys.isunix()
            process_group[] = Base.Libc.getpid(proc)
        end
        timer = Timer(Float64(timeout_s)) do _
            if proc !== nothing && process_running(proc)
                timed_out[] = true
                _kill_omp_process(proc, process_group[])
            end
        end
        wait(proc)
        completed = true
    finally
        timer === nothing || close(timer)
        if proc !== nothing
            # The stage owns the whole group, including children orphaned by a
            # normally exiting leader. No background work outlives this call.
            _kill_omp_process(proc, process_group[])
            if !completed
                try
                    wait(proc)
                catch
                    # Do not replace the exception that triggered cleanup.
                end
            end
        end
        close(stdin_io)
        stdout_io === nothing || close(stdout_io)
        stderr_io === nothing || close(stderr_io)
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
        get(parsed, "type", nothing) isa AbstractString || throw(_omp_error(backend, request, :invalid_output, "omp output line $line_number has no event type"))
        push!(events, parsed)
    end
    return events
end

function _assert_no_omp_fallback(backend::OmpBackend, request::StageRequest, events::Vector{Any})
    fallback_events = Set(["model_changed", "retry_fallback_applied", "retry_fallback_succeeded"])
    expected_provider, expected_model = split(backend.model, '/'; limit=2)
    identified = false
    for event in events
        event_type = get(event, "type", "")
        if event_type in fallback_events || occursin("fallback", event_type)
            throw(_omp_error(backend, request, :capability_mismatch, "omp reported a model fallback or model change"))
        end
        event_type == "message_end" || continue
        message = get(event, "message", nothing)
        message isa AbstractDict || throw(_omp_error(backend, request, :invalid_output, "omp returned a malformed message event"))
        get(message, "role", "") == "assistant" || continue
        provider = get(message, "provider", nothing)
        model = get(message, "model", nothing)
        provider == expected_provider && model == expected_model ||
            throw(_omp_error(backend, request, :capability_mismatch, "omp assistant message did not confirm the requested provider/model"))
        identified = true
    end
    identified || throw(_omp_error(backend, request, :capability_mismatch, "omp returned no assistant provider/model identity"))
    return nothing
end

function _assert_omp_tools(backend::OmpBackend, request::StageRequest, events::Vector{Any})
    allowed = Set(string.(request.tools))
    push!(allowed, "yield") # added automatically by --output-schema
    for event in events
        event_type = get(event, "type", "")
        event_type in ("tool_execution_start", "tool_execution_end") || continue
        tool_name = get(event, "toolName", nothing)
        tool_name isa AbstractString || throw(_omp_error(backend, request, :invalid_output, "omp returned a tool event without a name"))
        tool_name in allowed || throw(_omp_error(backend, request, :tool_denied, "omp attempted a tool outside the request allowlist"))
        if haskey(event, "isError") && !(event["isError"] isa Bool)
            throw(_omp_error(backend, request, :invalid_output, "omp returned a malformed tool error flag"))
        end
        if event_type == "tool_execution_end" && get(event, "isError", false) === true && tool_name != "yield"
            # Inspect locally for classification only; never copy tool output into
            # the exception, since it can contain package contents or credentials.
            denied = occursin(r"(?i)(permission|approval|denied|refused|not allowed)", JSON.json(event))
            kind = denied ? :tool_denied : :backend_failure
            throw(_omp_error(backend, request, kind, "omp read-only tool call failed"; retryable=!denied))
        end
    end
    return nothing
end

function _omp_yield_data(backend::OmpBackend, request::StageRequest, events::Vector{Any})
    yields = Any[]
    for event in events
        if get(event, "type", "") == "tool_execution_end" && get(event, "toolName", "") == "yield"
            push!(yields, event)
        end
    end
    isempty(yields) && throw(_omp_error(backend, request, :invalid_output, "omp ended without a structured yield"))

    successful = Any[]
    for event in yields
        get(event, "isError", true) === false || continue
        result = get(event, "result", nothing)
        result isa AbstractDict || throw(_omp_error(backend, request, :invalid_output, "omp yield had no result object"))
        details = get(result, "details", nothing)
        details isa AbstractDict && get(details, "status", "") == "success" ||
            throw(_omp_error(backend, request, :invalid_output, "omp yield did not report success"))
        data = get(details, "data", nothing)
        data isa AbstractDict || throw(_omp_error(backend, request, :invalid_output, "omp yield did not contain one structured object"))
        push!(successful, Dict{String,Any}(data))
    end
    length(successful) == 1 || throw(_omp_error(backend, request, :invalid_output, "omp returned ambiguous structured yields"))
    get(yields[end], "isError", true) === false ||
        throw(_omp_error(backend, request, :invalid_output, "omp ended with a failed structured yield"))
    return only(successful)
end

function _omp_attempt_count(events::Vector{Any})
    yield_attempts = count(events) do event
        get(event, "type", "") == "tool_execution_end" && get(event, "toolName", "") == "yield"
    end
    provider_retries = count(event -> get(event, "type", "") == "auto_retry_start", events)
    return max(1, yield_attempts + provider_retries)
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
        if !(usage isa AbstractDict)
            input_known = false
            output_known = false
            cached_known = false
            total_known = false
            cost_known = false
            continue
        end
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

function _omp_path_inside(path::AbstractString, root::AbstractString)
    relative = relpath(realpath(path), realpath(root))
    return !isabspath(relative) && !in("..", splitpath(relative))
end

function execute_stage_impl(backend::OmpBackend, request::StageRequest)
    request.allow_auxiliary_models && throw(_omp_error(
        backend,
        request,
        :capability_mismatch,
        "the omp prototype does not permit auxiliary model calls",
    ))
    return mktempdir() do workdir
        any(root -> _omp_path_inside(workdir, root), request.roots) && throw(_omp_error(
            backend,
            request,
            :invalid_request,
            "omp temporary workdir must be outside every stage root",
        ))
        schema_path = joinpath(workdir, "stage-schema.json")
        write(schema_path, JSON.json(request.schema))
        cmd = build_omp_cmd(backend, request, schema_path, workdir)
        completed = _run_omp_process(cmd, request.timeout_seconds, workdir, request.prompt)

        if completed.timed_out
            throw(_omp_error(backend, request, :timeout, "omp timed out after $(request.timeout_seconds) s and was killed"; retryable=true))
        end
        if completed.exit_code != 0
            kind = _omp_failure_kind(completed.exit_code, completed.stderr)
            detail = _safe_omp_detail(completed.stderr)
            throw(_omp_error(
                backend,
                request,
                kind,
                "omp exited with status $(completed.exit_code): $detail";
                retryable=kind in (:backend_failure, :timeout),
                exit_code=completed.exit_code,
            ))
        end

        events = _parse_omp_events(backend, request, completed.stdout)
        _assert_no_omp_fallback(backend, request, events)
        _assert_omp_tools(backend, request, events)
        data = _omp_yield_data(backend, request, events)
        usage, cost = _omp_usage_and_cost(events)
        metadata = ExecutionMetadata(backend_metadata(backend), request; attempts=_omp_attempt_count(events))
        return StageResult(
            data,
            usage === nothing ? TokenUsage() : usage,
            cost === nothing ? missing : cost,
            metadata,
        )
    end
end
