@testsnippet OmpFixtures begin
    function fake_omp_request(
        dir;
        schema=Dict{String,Any}("type" => "object"),
        tools=[:read],
        timeout_seconds=5.0,
        max_cost_usd=1.0,
        prompt="read the fixture and return structured output",
    )
        return PackageScanner.StageRequest(
            stage=:test,
            prompt=prompt,
            schema=schema,
            roots=[dir],
            tools=tools,
            thinking=:medium,
            timeout_seconds=timeout_seconds,
            max_cost_usd=max_cost_usd,
        )
    end

    function write_fake_omp(dir, body; consume_stdin=true)
        path = joinpath(dir, "omp")
        prefix = consume_stdin ? "cat >/dev/null\n" : ""
        write(path, "#!/bin/sh\n" * prefix * body)
        chmod(path, 0o755)
        return path
    end

    function fake_omp_identity(response_id="call-1"; with_usage=true)
        usage = with_usage ? ",\"usage\":{\"input\":1,\"output\":1,\"cacheRead\":0,\"totalTokens\":2,\"cost\":{\"total\":0.001}}" : ""
        return "{\"type\":\"message_end\",\"message\":{\"role\":\"assistant\",\"provider\":\"mistral\",\"model\":\"mistral-5-0-flash\",\"responseId\":\"$response_id\"$usage}}"
    end

    fake_omp_yield(data="{}") = "{\"type\":\"tool_execution_end\",\"toolName\":\"yield\",\"result\":{\"details\":{\"status\":\"success\",\"data\":$data}},\"isError\":false}"

    flag_value(cmd, flag) = cmd.exec[findfirst(==(flag), cmd.exec) + 1]

    function captured_omp_error(f)
        try
            f()
            return nothing
        catch err
            return err
        end
    end
end

@testitem "omp command is explicit, headless, and read-only" setup = [OmpFixtures] begin
    using PackageScanner
    mktempdir() do dir
        request = fake_omp_request(dir; tools=[:read, :grep], max_cost_usd=2.5)
        backend = PackageScanner.OmpBackend(
            executable=joinpath(dir, "omp"),
            model="mistral/mistral-5-0-flash",
            profile="jpe-prototype",
            harness_version="test",
        )
        cmd = PackageScanner.build_omp_cmd(backend, request, joinpath(dir, "schema.json"), dir)
        @test flag_value(cmd, "--model") == "mistral/mistral-5-0-flash"
        @test flag_value(cmd, "--smol") == "mistral/mistral-5-0-flash"
        @test flag_value(cmd, "--slow") == "mistral/mistral-5-0-flash"
        @test flag_value(cmd, "--plan") == "mistral/mistral-5-0-flash"
        @test flag_value(cmd, "--thinking") == "medium"
        @test flag_value(cmd, "--output-schema-mode") == "strict"
        @test flag_value(cmd, "--tools") == "read,grep"
        @test flag_value(cmd, "--profile") == "jpe-prototype"
        @test flag_value(cmd, "--max-cost") == "2.5"
        @test flag_value(cmd, "--cwd") == dir
        @test flag_value(cmd, "--add-dir") == dir
        @test !(request.prompt in cmd.exec)
        @test "--no-prewalk" in cmd.exec
        @test "--no-pty" in cmd.exec
        @test "--untrusted-project" in cmd.exec
        @test "--no-context-files" in cmd.exec
        @test "--no-rules" in cmd.exec
        @test "--no-skills" in cmd.exec
        @test "--no-extensions" in cmd.exec
        @test "--no-judge" in cmd.exec
        @test "--no-spotlight" in cmd.exec
        @test "--offline" in cmd.exec
        @test "--no-tools" in cmd.exec
        @test !("write" in cmd.exec)
        @test !("bash" in cmd.exec)
        @test_throws ArgumentError PackageScanner.OmpBackend(model="mistral-5-0-flash")
        @test_throws ArgumentError PackageScanner.OmpBackend(model="mistral/")
        @test_throws ArgumentError PackageScanner.OmpBackend(model="mistral/foo/bar")
    end
end

@testitem "omp backend parses structured yield usage and cost" setup = [OmpFixtures] begin
    using PackageScanner
    mktempdir() do dir
        capture = joinpath(dir, "args.txt")
        executable = write_fake_omp(dir, """
printf '%s\\n' "\$@" > "$capture"
printf '%s\\n' '{"type":"message_end","message":{"role":"assistant","provider":"mistral","model":"mistral-5-0-flash","responseId":"call-1","usage":{"input":11,"output":7,"cacheRead":3,"totalTokens":21,"cost":{"total":0.012}}}}'
printf '%s\\n' '{"type":"message_end","message":{"role":"assistant","provider":"mistral","model":"mistral-5-0-flash","responseId":"call-2","usage":{"input":5,"output":2,"cacheRead":1,"totalTokens":8,"cost":{"total":0.003}}}}'
printf '%s\\n' '{"type":"tool_execution_end","toolName":"yield","result":{"details":{"status":"success","data":{"value":"ok"}}},"isError":false}'
""")
        schema = Dict{String,Any}(
            "type" => "object",
            "properties" => Dict{String,Any}("value" => Dict{String,Any}("type" => "string")),
            "required" => ["value"],
            "additionalProperties" => false,
        )
        backend = PackageScanner.OmpBackend(executable=executable, harness_version="test")
        result = PackageScanner.execute_stage(backend, fake_omp_request(dir; schema=schema))
        @test result.data["value"] == "ok"
        @test result.usage.input_tokens == 16
        @test result.usage.output_tokens == 9
        @test result.usage.cached_input_tokens == 4
        @test result.usage.total_tokens == 29
        @test result.cost_usd == 0.015
        @test result.metadata.attempts == 1
        @test result.metadata.harness == "omp"
        @test result.metadata.harness_version == "test"
        @test occursin("--model", read(capture, String))
        @test occursin("mistral/mistral-5-0-flash", read(capture, String))
    end
end

@testitem "omp backend rejects schema-invalid yield data" setup = [OmpFixtures] begin
    using PackageScanner
    mktempdir() do dir
        executable = write_fake_omp(dir, """
printf '%s\\n' '$(fake_omp_identity())'
printf '%s\\n' '{"type":"tool_execution_end","toolName":"yield","result":{"details":{"status":"success","data":{"value":7}}},"isError":false}'
""")
        schema = Dict{String,Any}(
            "type" => "object",
            "properties" => Dict{String,Any}("value" => Dict{String,Any}("type" => "string")),
            "required" => ["value"],
        )
        backend = PackageScanner.OmpBackend(executable=executable)
        err = captured_omp_error() do
            PackageScanner.execute_stage(backend, fake_omp_request(dir; schema=schema))
        end
        @test err isa PackageScanner.StageExecutionError
        @test err.kind == :invalid_output
    end
end

@testitem "omp backend maps cost errors and redacts secrets" setup = [OmpFixtures] begin
    using PackageScanner
    mktempdir() do dir
        canaries = ["token=super-secret", "password=password-canary", "Bearer bearer-canary", "cookie=cookie-canary", "https://host/?key=url-canary"]
        executable = write_fake_omp(dir, "echo 'token=super-secret password=password-canary Bearer bearer-canary cookie=cookie-canary https://host/?key=url-canary' >&2\nexit 3\n")
        backend = PackageScanner.OmpBackend(executable=executable)
        err = captured_omp_error() do
            PackageScanner.execute_stage(backend, fake_omp_request(dir))
        end
        @test err isa PackageScanner.StageExecutionError
        @test err.kind == :cost_limit
        @test err.exit_code == 3
        detail = PackageScanner._safe_omp_detail(join(canaries, " "))
        for canary in canaries
            @test !occursin(canary, detail)
            @test !occursin(canary, sprint(showerror, err))
        end
    end
end

@testitem "omp backend maps usage errors to invalid requests" setup = [OmpFixtures] begin
    using PackageScanner
    mktempdir() do dir
        executable = write_fake_omp(dir, "exit 2\n")
        backend = PackageScanner.OmpBackend(executable=executable)
        err = captured_omp_error() do
            PackageScanner.execute_stage(backend, fake_omp_request(dir))
        end
        @test err isa PackageScanner.StageExecutionError
        @test err.kind == :invalid_request
        @test err.exit_code == 2
    end
end

@testitem "omp backend kills a timed-out process group even when TERM is ignored" setup = [OmpFixtures] begin
    using PackageScanner
    mktempdir() do dir
        marker = joinpath(dir, "grandchild-survived")
        pidfile = joinpath(dir, "grandchild.pid")
        executable = write_fake_omp(dir, """
trap '' TERM
( sleep 1; touch '$marker' ) &
echo \$! > '$pidfile'
wait \$!
""")
        backend = PackageScanner.OmpBackend(executable=executable)
        started = time()
        err = captured_omp_error() do
            PackageScanner.execute_stage(backend, fake_omp_request(dir; timeout_seconds=0.5))
        end
        @test err isa PackageScanner.StageExecutionError
        @test err.kind == :timeout
        @test time() - started < 5
        @test isfile(pidfile)
        sleep(1.2)
        @test !isfile(marker)
    end
end

@testitem "omp backend cleans up grandchildren after normal leader exit" setup = [OmpFixtures] begin
    using PackageScanner
    mktempdir() do dir
        marker = joinpath(dir, "normal-grandchild-survived")
        executable = write_fake_omp(dir, """
( sleep 1; touch '$marker' ) &
printf '%s\\n' '$(fake_omp_identity())'
printf '%s\\n' '$(fake_omp_yield())'
""")
        backend = PackageScanner.OmpBackend(executable=executable)
        result = PackageScanner.execute_stage(backend, fake_omp_request(dir))
        @test result.data == Dict{String,Any}()
        sleep(1.2)
        @test !isfile(marker)
    end
end

@testitem "omp backend rejects a temporary workdir inside granted roots" setup = [OmpFixtures] begin
    using PackageScanner
    mktempdir() do dir
        marker = joinpath(dir, "launched")
        executable = write_fake_omp(dir, "touch '$marker'\n")
        backend = PackageScanner.OmpBackend(executable=executable)
        withenv("TMPDIR" => dir) do
            err = captured_omp_error() do
                PackageScanner.execute_stage(backend, fake_omp_request(dir))
            end
            @test err isa PackageScanner.StageExecutionError
            @test err.kind == :invalid_request
        end
        @test !isfile(marker)
    end
end

@testitem "omp backend rejects malformed output and model fallback" setup = [OmpFixtures] begin
    using PackageScanner
    mktempdir() do dir
        malformed = write_fake_omp(dir, "printf 'not json\\n'\n")
        backend = PackageScanner.OmpBackend(executable=malformed)
        err = captured_omp_error() do
            PackageScanner.execute_stage(backend, fake_omp_request(dir))
        end
        @test err isa PackageScanner.StageExecutionError
        @test err.kind == :invalid_output
    end

    mktempdir() do dir
        fallback = write_fake_omp(dir, """
printf '%s\\n' '{"type":"retry_fallback_applied"}'
printf '%s\\n' '{"type":"tool_execution_end","toolName":"yield","result":{"details":{"status":"success","data":{}}},"isError":false}'
""")
        backend = PackageScanner.OmpBackend(executable=fallback)
        err = captured_omp_error() do
            PackageScanner.execute_stage(backend, fake_omp_request(dir))
        end
        @test err isa PackageScanner.StageExecutionError
        @test err.kind == :capability_mismatch
    end
end

@testitem "omp backend rejects a different reported model" setup = [OmpFixtures] begin
    using PackageScanner
    mktempdir() do dir
        executable = write_fake_omp(dir, """
printf '%s\\n' '{"type":"message_end","message":{"role":"assistant","provider":"mistral","model":"another-model","usage":{"input":1,"output":1,"cacheRead":0,"totalTokens":2,"cost":{"total":0.001}}}}'
printf '%s\\n' '{"type":"tool_execution_end","toolName":"yield","result":{"details":{"status":"success","data":{}}},"isError":false}'
""")
        backend = PackageScanner.OmpBackend(executable=executable)
        err = captured_omp_error() do
            PackageScanner.execute_stage(backend, fake_omp_request(dir))
        end
        @test err isa PackageScanner.StageExecutionError
        @test err.kind == :capability_mismatch
    end
end

@testitem "omp backend sends prompts over stdin and requires model identity" setup = [OmpFixtures] begin
    using PackageScanner
    mktempdir() do dir
        prompt = "/retry\nstdin-prompt-canary"
        capture = joinpath(dir, "stdin.txt")
        args_capture = joinpath(dir, "args.txt")
        executable = write_fake_omp(dir, """
printf '%s\\n' "\$@" > '$args_capture'
cat > '$capture'
printf '%s\\n' '$(fake_omp_identity())'
printf '%s\\n' '$(fake_omp_yield())'
"""; consume_stdin=false)
        backend = PackageScanner.OmpBackend(executable=executable)
        result = PackageScanner.execute_stage(backend, fake_omp_request(dir; prompt=prompt))
        @test result.data == Dict{String,Any}()
        @test read(capture, String) == prompt
        @test !occursin("stdin-prompt-canary", read(args_capture, String))
    end

    mktempdir() do dir
        executable = write_fake_omp(dir, "printf '%s\\n' '$(fake_omp_yield())'\n")
        backend = PackageScanner.OmpBackend(executable=executable)
        err = captured_omp_error() do
            PackageScanner.execute_stage(backend, fake_omp_request(dir))
        end
        @test err isa PackageScanner.StageExecutionError
        @test err.kind == :capability_mismatch
    end
end

@testitem "omp backend rejects partial usage and ambiguous yields" setup = [OmpFixtures] begin
    using PackageScanner
    mktempdir() do dir
        executable = write_fake_omp(dir, """
printf '%s\\n' '$(fake_omp_identity("call-1"))'
printf '%s\\n' '$(fake_omp_identity("call-2"; with_usage=false))'
printf '%s\\n' '$(fake_omp_yield())'
""")
        backend = PackageScanner.OmpBackend(executable=executable)
        result = PackageScanner.execute_stage(backend, fake_omp_request(dir))
        @test result.usage.input_tokens === missing
        @test result.usage.output_tokens === missing
        @test result.usage.cached_input_tokens === missing
        @test result.usage.total_tokens === missing
        @test result.cost_usd === missing
    end

    mktempdir() do dir
        executable = write_fake_omp(dir, """
printf '%s\\n' '$(fake_omp_identity())'
printf '%s\\n' '$(fake_omp_yield("{\"value\":\"first\"}"))'
printf '%s\\n' '$(fake_omp_yield("{\"value\":\"second\"}"))'
""")
        backend = PackageScanner.OmpBackend(executable=executable)
        err = captured_omp_error() do
            PackageScanner.execute_stage(backend, fake_omp_request(dir))
        end
        @test err isa PackageScanner.StageExecutionError
        @test err.kind == :invalid_output
    end
end

@testitem "omp backend classifies authentication and tool denial without leaking output" setup = [OmpFixtures] begin
    using PackageScanner
    mktempdir() do dir
        executable = write_fake_omp(dir, "echo 'Error: invalid API key=auth-canary' >&2\nexit 1\n")
        backend = PackageScanner.OmpBackend(executable=executable)
        err = captured_omp_error() do
            PackageScanner.execute_stage(backend, fake_omp_request(dir))
        end
        @test err isa PackageScanner.StageExecutionError
        @test err.kind == :authentication
        @test !occursin("auth-canary", sprint(showerror, err))
    end

    mktempdir() do dir
        executable = write_fake_omp(dir, """
printf '%s\\n' '$(fake_omp_identity())'
printf '%s\\n' '{"type":"tool_execution_end","toolName":"read","result":{"content":[{"type":"text","text":"Permission denied: tool-canary"}]},"isError":true}'
printf '%s\\n' '$(fake_omp_yield())'
""")
        backend = PackageScanner.OmpBackend(executable=executable)
        err = captured_omp_error() do
            PackageScanner.execute_stage(backend, fake_omp_request(dir))
        end
        @test err isa PackageScanner.StageExecutionError
        @test err.kind == :tool_denied
        @test !occursin("tool-canary", sprint(showerror, err))
    end

    mktempdir() do dir
        executable = write_fake_omp(dir, """
printf '%s\\n' '$(fake_omp_identity())'
printf '%s\\n' '{"type":"tool_execution_start","toolName":"bash","args":{"command":"true"}}'
printf '%s\\n' '$(fake_omp_yield())'
""")
        backend = PackageScanner.OmpBackend(executable=executable)
        err = captured_omp_error() do
            PackageScanner.execute_stage(backend, fake_omp_request(dir))
        end
        @test err isa PackageScanner.StageExecutionError
        @test err.kind == :tool_denied
    end
end

@testitem "omp backend reports harness retry attempts" setup = [OmpFixtures] begin
    using PackageScanner
    mktempdir() do dir
        executable = write_fake_omp(dir, """
printf '%s\\n' '{"type":"auto_retry_start"}'
printf '%s\\n' '$(fake_omp_identity())'
printf '%s\\n' '$(fake_omp_yield())'
""")
        backend = PackageScanner.OmpBackend(executable=executable)
        result = PackageScanner.execute_stage(backend, fake_omp_request(dir))
        @test result.metadata.attempts == 2
    end
end

@testitem "Stage C prototype builds a scoped request and runs through omp" setup = [OmpFixtures] begin
    using PackageScanner
    mktempdir() do dir
        paper = joinpath(dir, "paper.tex")
        write(paper, "A public synthetic paper fixture.")
        request = PackageScanner.claims_stage_request(paper)
        @test request.stage == :claims_extraction
        @test request.roots == [dir]
        @test request.tools == [:read]
        @test occursin(paper, request.prompt)
        @test request.schema["required"] == ["data_sources", "data_processing_steps", "tables", "figures", "descriptive_stats"]

        executable = write_fake_omp(dir, """
printf '%s\\n' '$(fake_omp_identity())'
printf '%s\\n' '{"type":"tool_execution_end","toolName":"yield","result":{"details":{"status":"success","data":{"data_sources":[],"data_processing_steps":[],"tables":[],"figures":[],"descriptive_stats":[]}}},"isError":false}'
""")
        backend = PackageScanner.OmpBackend(executable=executable, harness_version="test")
        result = PackageScanner.run_omp_claims_extraction(backend, paper)
        @test result.data["data_sources"] == Any[]
        @test result.data["descriptive_stats"] == Any[]
        @test result.metadata.model == "mistral/mistral-5-0-flash"
    end
end
