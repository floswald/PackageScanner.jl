@testsnippet OmpFixtures begin
    function fake_omp_request(
        dir;
        schema=Dict{String,Any}("type" => "object"),
        tools=[:read],
        timeout_seconds=5.0,
        max_cost_usd=1.0,
    )
        return PackageScanner.StageRequest(
            stage=:test,
            prompt="read the fixture and return structured output",
            schema=schema,
            roots=[dir],
            tools=tools,
            thinking=:medium,
            timeout_seconds=timeout_seconds,
            max_cost_usd=max_cost_usd,
        )
    end

    function write_fake_omp(dir, body)
        path = joinpath(dir, "omp")
        write(path, "#!/bin/sh\n" * body)
        chmod(path, 0o755)
        return path
    end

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
        @test flag_value(cmd, "--thinking") == "medium"
        @test flag_value(cmd, "--output-schema-mode") == "strict"
        @test flag_value(cmd, "--tools") == "read,grep"
        @test flag_value(cmd, "--profile") == "jpe-prototype"
        @test flag_value(cmd, "--max-cost") == "2.5"
        @test flag_value(cmd, "--cwd") == dir
        @test flag_value(cmd, "--add-dir") == dir
        @test cmd.exec[end] == request.prompt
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
        executable = write_fake_omp(dir, "echo 'token=super-secret' >&2\nexit 3\n")
        backend = PackageScanner.OmpBackend(executable=executable)
        err = captured_omp_error() do
            PackageScanner.execute_stage(backend, fake_omp_request(dir))
        end
        @test err isa PackageScanner.StageExecutionError
        @test err.kind == :cost_limit
        @test err.exit_code == 3
        @test !occursin("super-secret", sprint(showerror, err))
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

@testitem "omp backend kills a timed-out child" setup = [OmpFixtures] begin
    using PackageScanner
    mktempdir() do dir
        executable = write_fake_omp(dir, "sleep 30\n")
        backend = PackageScanner.OmpBackend(executable=executable)
        started = time()
        err = captured_omp_error() do
            PackageScanner.execute_stage(backend, fake_omp_request(dir; timeout_seconds=0.2))
        end
        @test err isa PackageScanner.StageExecutionError
        @test err.kind == :timeout
        @test time() - started < 5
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
printf '%s\\n' '{"type":"tool_execution_end","toolName":"yield","result":{"details":{"status":"success","data":{"data_sources":[],"data_processing_steps":[],"tables":[],"figures":[],"descriptive_stats":[]}}},"isError":false}'
""")
        backend = PackageScanner.OmpBackend(executable=executable, harness_version="test")
        result = PackageScanner.run_omp_claims_extraction(backend, paper)
        @test result.data["data_sources"] == Any[]
        @test result.data["descriptive_stats"] == Any[]
        @test result.metadata.model == "mistral/mistral-5-0-flash"
    end
end
