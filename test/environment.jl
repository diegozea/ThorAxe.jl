@testitem "Child environments and working directories" begin
    using ThorAxe

    before = copy(ENV)
    here = pwd()
    env = ThorAxe.command_env()
    # Do not print the environment if a check fails.
    parent_unchanged() = ENV == before && pwd() == here
    @test parent_unchanged()
    check_env(cmd) = parent_unchanged() && cmd.env !== nothing
    @test transcript_query("dummy"; runner = check_env)
    @test_throws ArgumentError ThorAxe.transcript_query("dummy"; env, withenv = identity)

    mktempdir() do dir
        # Both runners must enter before either can finish, even on one thread.
        entered = Threads.Atomic{Int}(0)
        function runner(cmd)
            Threads.atomic_add!(entered, 1)
            timedwait(() -> entered[] == 2, 10) == :ok || return false
            return parent_unchanged() && cmd.dir == dir && cmd.env == setenv(cmd, env).env
        end
        a = Threads.@spawn thoraxe(; aligner = "unused", env, dir, runner)
        b = Threads.@spawn add_transcripts("a", "b"; env, dir, runner)
        @test fetch(a)
        @test fetch(b)
        @test parent_unchanged()
    end
end

@testitem "Process results and errors omit environment values" begin
    using ThorAxe

    marker = "private-test-value"
    env = Dict("TEST_MARKER" => marker)
    pending = transcript_query("dummy"; env, runner = identity)
    @test pending.env == ["TEST_MARKER=$marker"]
    mktempdir() do dir
        # Avoid external tools and exercise the same redirection as the CLI.
        function invoke(parts; kwargs...)
            try
                return ThorAxe._run_cli_command(
                    parts; env, dir, stdout = devnull, kwargs...)
            catch err
                @test all(e -> !occursin(marker, sprint(showerror, e.exception)),
                    current_exceptions())
                return err
            end
        end
        cmd = Base.julia_cmd()
        for runner in (run, c -> run(c))
            ok = invoke(`$cmd --startup-file=no -e 'exit(0)'`.exec; runner)
            @test ok isa Base.Process
            @test !occursin(marker, repr(ok))
            failure = invoke(`$cmd --startup-file=no -e 'exit(7)'`.exec; runner)
            @test failure isa Base.ProcessFailedException
            @test invoke(["./nonexistent"]; runner) isa Base.IOError
        end
        path = joinpath(dir, "missing", "out.log")
        err = invoke(["./nonexistent"]; stdout = path)
        @test occursin(path, sprint(showerror, err))
        @test env["TEST_MARKER"] == marker
    end
end
