@testitem "update_runner_cmd - default ssh command" begin
    cmd = PackageScanner.update_runner_cmd()
    @test cmd.exec[1] == "ssh"
    @test "BatchMode=yes" in cmd.exec
    @test cmd.exec[end-1] == "unito"
    @test cmd.exec[end] == "cd ~/julia-runner-env && ~/.juliaup/bin/julia --project=. -e 'using Pkg; Pkg.update(\"PackageScanner\"); Pkg.status(\"PackageScanner\")'"
end

@testitem "update_runner_cmd - host, env and package are configurable" begin
    cmd = PackageScanner.update_runner_cmd(host = "other-box", env = "/opt/runner-env", pkg = "JSON",
                                           julia = "/usr/local/bin/julia")
    @test cmd.exec[end-1] == "other-box"
    @test startswith(cmd.exec[end], "cd /opt/runner-env && /usr/local/bin/julia --project=. ")
    @test occursin("Pkg.update(\"JSON\")", cmd.exec[end])
end

@testitem "update_runner_cmd - rejects values that would break the remote shell" begin
    @test_throws ArgumentError PackageScanner.update_runner_cmd(host = "unito; rm -rf ~")
    @test_throws ArgumentError PackageScanner.update_runner_cmd(env = "~/env && echo hi")
    @test_throws ArgumentError PackageScanner.update_runner_cmd(pkg = "Foo\"); run(`ls`")
    @test_throws ArgumentError PackageScanner.update_runner_cmd(julia = "julia; ls")
end

@testitem "update_runner - unreachable host gives a clear error" begin
    # ssh to an invalid host name fails fast (BatchMode, no prompt)
    @test_throws r"update_runner failed on no-such-host.invalid" PackageScanner.update_runner(host = "no-such-host.invalid")
end
