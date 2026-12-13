@testitem "is_journal_office_upload" begin
    using PackageScanner
    @test PackageScanner.is_journal_office_upload("/some/dir/Connie - 20200631.zip")
    @test !PackageScanner.is_journal_office_upload("/some/dir/pablo brañas garza - revised ms.pdf")
end

@testitem "find_paper_pdf - prefers author upload over journal-office upload" begin
    using PackageScanner
    mktempdir() do dir
        write(joinpath(dir, "Connie - 123.pdf"), "journal office copy")
        write(joinpath(dir, "author draft.pdf"), "author copy")

        @test PackageScanner.find_paper_pdf(dir) == joinpath(dir, "author draft.pdf")
    end
end

@testitem "find_paper_pdf - falls back to journal-office upload if it's the only one" begin
    using PackageScanner
    mktempdir() do dir
        write(joinpath(dir, "Connie - 123.pdf"), "journal office copy")

        @test PackageScanner.find_paper_pdf(dir) == joinpath(dir, "Connie - 123.pdf")
    end
end

@testitem "find_paper_pdf - paper.pdf wins over everything, including journal-office naming" begin
    using PackageScanner
    mktempdir() do dir
        write(joinpath(dir, "Connie - 123.pdf"), "journal office copy")
        write(joinpath(dir, "paper.pdf"), "the real one")

        @test PackageScanner.find_paper_pdf(dir) == joinpath(dir, "paper.pdf")
    end
end

@testitem "find_paper_pdf - no pdf anywhere returns nothing, then finds one once added" begin
    using PackageScanner
    mktempdir() do dir
        @test isnothing(PackageScanner.find_paper_pdf(dir))

        write(joinpath(dir, "notes.txt"), "not a pdf")
        @test isnothing(PackageScanner.find_paper_pdf(dir))

        write(joinpath(dir, "appendix.pdf"), "fake pdf bytes")
        @test PackageScanner.find_paper_pdf(dir) == joinpath(dir, "appendix.pdf")

        # paper.pdf is preferred over an alphabetically-earlier file
        write(joinpath(dir, "AAA_cover_letter.pdf"), "fake pdf bytes")
        write(joinpath(dir, "paper.pdf"), "fake pdf bytes")
        @test PackageScanner.find_paper_pdf(dir) == joinpath(dir, "paper.pdf")
    end
end

@testitem "find_paper_pdf - recurses into subfolders" begin
    using PackageScanner
    mktempdir() do dir
        subdir = joinpath(dir, "paper-source")
        mkpath(subdir)
        write(joinpath(subdir, "main.pdf"), "fake pdf bytes")
        @test PackageScanner.find_paper_pdf(dir) == joinpath(subdir, "main.pdf")
    end
end

@testitem "claims_extraction_prompt - references the given path" begin
    using PackageScanner
    prompt = PackageScanner.claims_extraction_prompt("/tmp/flattened.tex")
    @test occursin("/tmp/flattened.tex", prompt)
    @test occursin("no code execution", prompt)
    @test occursin("Resolve cross-references", prompt)
    @test occursin("Skip purely conceptual figures", prompt)
end

@testitem "CLAIMS_JSON_SCHEMA - parses and has the expected fields" begin
    using PackageScanner
    using JSON
    schema = JSON.parse(PackageScanner.CLAIMS_JSON_SCHEMA)
    @test Set(keys(schema["properties"])) ==
          Set(["data_sources", "data_processing_steps", "tables", "figures", "descriptive_stats"])

    table_props = schema["properties"]["tables"]["items"]["properties"]
    @test haskey(table_props, "controls")
    @test haskey(table_props, "key_regressors")
    @test table_props["n"]["type"] == ["integer", "null"]

    dps_props = schema["properties"]["data_processing_steps"]["items"]["properties"]
    @test Set(keys(dps_props)) == Set(["description", "variables_involved"])
end

@testitem "CLAIMS_JSON_SCHEMA - descriptive_stats fields are strings to preserve decimals" begin
    using PackageScanner
    using JSON
    schema = JSON.parse(PackageScanner.CLAIMS_JSON_SCHEMA)
    ds_props = schema["properties"]["descriptive_stats"]["items"]["properties"]
    @test Set(keys(ds_props)) == Set(["variable", "subgroup", "n", "mean", "sd", "min", "max"])
    @test ds_props["mean"]["type"] == ["string", "null"]
    @test ds_props["sd"]["type"] == ["string", "null"]
    @test ds_props["n"]["type"] == ["integer", "null"]
end

@testitem "claude_jpe_config_dir - ignores inherited CLAUDE_CONFIG_DIR" begin
    using PackageScanner
    withenv("CLAUDE_CONFIG_DIR" => nothing) do
        @test PackageScanner.claude_jpe_config_dir() == joinpath(homedir(), ".claude-jpe")
    end
    withenv("CLAUDE_CONFIG_DIR" => "/custom/dir") do
        @test PackageScanner.claude_jpe_config_dir() == joinpath(homedir(), ".claude-jpe")
    end
end

@testitem "build_claude_claims_cmd - flags and env" begin
    using PackageScanner
    # stub CLI on PATH: CI has no `claude`, and the builder only needs to find it
    bindir = mktempdir()
    write(joinpath(bindir, "claude"), "#!/bin/sh\n")
    chmod(joinpath(bindir, "claude"), 0o755)

    withenv(
        "PATH" => bindir * ":" * ENV["PATH"],
        "CLAUDE_CONFIG_DIR" => "/custom/claude-config",
        "ANTHROPIC_API_KEY" => "sk-fake",
        "ANTHROPIC_AUTH_TOKEN" => "fake",
        "CLAUDE_CODE_OAUTH_TOKEN" => "fake",
    ) do
        cmd = PackageScanner.build_claude_claims_cmd("/tmp/flattened.tex"; effort = "medium")
        cmd_str = string(cmd)
        @test occursin("--safe-mode", cmd_str)
        @test cmd.exec[findfirst(==("--model"), cmd.exec) + 1] == "sonnet"
        @test occursin("--tools", cmd_str)
        @test occursin("Read", cmd_str)
        @test occursin("--json-schema", cmd_str)
        @test occursin("--effort", cmd_str)
        @test occursin("medium", cmd_str)
        @test "CLAUDE_CONFIG_DIR=$(joinpath(homedir(), ".claude-jpe"))" in cmd.env
        @test !any(startswith("ANTHROPIC_API_KEY="), cmd.env)
        @test !any(startswith("ANTHROPIC_AUTH_TOKEN="), cmd.env)
        @test !any(startswith("CLAUDE_CODE_OAUTH_TOKEN="), cmd.env)
        @test occursin("--add-dir", cmd_str)
        @test occursin("/tmp", cmd_str)
    end
end

@testitem "run_claude_json - surfaces the CLI error, never the environment" begin
    fail(script) = try
        PackageScanner.run_claude_json(setenv(`sh -c $script`, "SECRET_URL" => "https://secret.example"))
    catch e
        sprint(showerror, e)
    end

    msg = fail("echo '{\"is_error\": true, \"result\": \"Not logged in\"}'; exit 1")
    @test occursin("Not logged in", msg)
    @test occursin("exit 1", msg)
    @test !occursin("secret.example", msg)

    msg = fail("exit 2")
    @test occursin("no JSON output", msg)
    @test !occursin("secret.example", msg)

    ok = PackageScanner.run_claude_json(`echo '{"is_error": false, "result": "fine"}'`)
    @test ok["result"] == "fine"
end

@testitem "run_claude_json - kills a hung child after timeout_s" begin
    using PackageScanner
    t = @elapsed err = try
        PackageScanner.run_claude_json(`sleep 30`; timeout_s = 1)
        nothing
    catch e
        e
    end
    @test err isa ErrorException
    @test occursin("timed out after 1 s", err.msg)
    @test t < 10
end

@testitem "run_claude_json - child stdin is devnull, never the parent's" begin
    using PackageScanner
    # `cat` echoes stdin: with devnull it reads EOF at once and prints nothing,
    # so the output is not JSON -> error, and no hang.
    t = @elapsed @test_throws ErrorException PackageScanner.run_claude_json(`cat`; timeout_s = 5)
    @test t < 4
end
