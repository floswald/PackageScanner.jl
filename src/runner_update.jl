# Keep the remote gh-runner's PackageScanner current. The runner executes
# runner_precheck.jl in its own Julia environment (~/julia-runner-env on the
# runner host), which tracks PackageScanner.jl's main branch; merging a PR
# here does nothing there until that environment is updated.

"""
    update_runner_cmd(; host = "unito", env = "~/julia-runner-env", pkg = "PackageScanner",
                      julia = "~/.juliaup/bin/julia") -> Cmd

The `ssh` command `update_runner` runs: on `host`, `cd` into `env` and run
`Pkg.update(pkg)` (the REPL's `up PackageScanner`) in that project, then
print the package's status line so the new commit shows in the output.
`julia` is an explicit path because a non-interactive `ssh` session does
not read the shell startup files that put juliaup on the `PATH`; the
default is the juliaup launcher the runner service itself uses.
`BatchMode` and a connect timeout make it fail fast instead of hanging at a
password prompt or on an unreachable host.
"""
function update_runner_cmd(; host::AbstractString = "unito",
                           env::AbstractString = "~/julia-runner-env",
                           pkg::AbstractString = "PackageScanner",
                           julia::AbstractString = "~/.juliaup/bin/julia")
    # host, env and pkg end up in a remote shell command: allow only plain names and paths.
    occursin(r"^[A-Za-z0-9._@-]+$", host) || throw(ArgumentError("invalid host: $host"))
    occursin(r"^[A-Za-z0-9._~/-]+$", env) || throw(ArgumentError("invalid env path: $env"))
    occursin(r"^[A-Za-z0-9._~/+-]+$", julia) || throw(ArgumentError("invalid julia path: $julia"))
    occursin(r"^[A-Za-z][A-Za-z0-9_]*$", pkg) || throw(ArgumentError("invalid package name: $pkg"))
    julia_code = "using Pkg; Pkg.update(\"$pkg\"); Pkg.status(\"$pkg\")"
    remote = "cd $env && $julia --project=. -e '$julia_code'"
    return Cmd(["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=15", host, remote])
end

"""
    update_runner(; host = "unito", env = "~/julia-runner-env", pkg = "PackageScanner",
                  julia = "~/.juliaup/bin/julia")

Update the PackageScanner the remote gh-runner uses: `ssh host`, `cd env`,
then `up PackageScanner` in that Julia project, which pulls the latest
`main` from GitHub. Output streams to this terminal. Run it after merging a
PackageScanner PR.

Needs the `host` alias in `~/.ssh/config` with key-based login, and for
`unito` the university VPN switched on. Throws if `ssh` or the update fails.
"""
function update_runner(; host::AbstractString = "unito",
                       env::AbstractString = "~/julia-runner-env",
                       pkg::AbstractString = "PackageScanner",
                       julia::AbstractString = "~/.juliaup/bin/julia")
    cmd = update_runner_cmd(; host = host, env = env, pkg = pkg, julia = julia)
    @info "Updating $pkg on runner host $host ($env)"
    try
        run(cmd)
    catch e
        e isa ProcessFailedException || rethrow()
        error("update_runner failed on $host. Is the VPN on and `ssh $host` working? " *
              "(exit code $(e.procs[1].exitcode))")
    end
    @info "✓ $pkg updated on $host"
    return nothing
end
