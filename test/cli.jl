@testsnippet CaptureCommand begin
    using ThorAxe

    # Inspect the command without activating Conda or starting a process.
    capture = (; env = Dict{String, String}(), runner = identity)
end

@testitem "default CLI command" setup = [CaptureCommand] begin
    parts = thoraxe(; capture...).exec
    # Expect the same ordering exposed by `thoraxe --help`.
    expected = [
        "thoraxe",
        "--inputdir", ".",
        "--outputdir", "",
        "--aligner", ThorAxe.aligner_executable(),
        "--maxtsl", "3",
        "--minlen", "4",
        "--mingenes", "1",
        "--mintranscripts", "2",
        "--coverage", "80.0",
        "--identity", "30.0",
        "--gapopen", "-10",
        "--gapextend", "-1",
        "--padding", "10",
        "--canonical_criteria", ThorAxe.THORAXE_DEFAULTS.canonical_criteria
    ]
    @test parts == expected
end

@testitem "space-safe default aligner path" begin
    using ThorAxe

    space_dir = mktempdir(; prefix = "thor axe ")
    space_aligner = joinpath(space_dir, ThorAxe.ALIGNER_NAME)
    cp(ThorAxe.aligner_executable(), space_aligner; force = true)
    chmod(space_aligner, 0o755)

    safe_aligner = ThorAxe._space_safe_aligner_path(space_aligner)

    @test isfile(safe_aligner)
    @test !occursin(r"\s", safe_aligner)
end

@testitem "CLI keyword overrides" setup = [CaptureCommand] begin
    parts = thoraxe("/data/in", "/data/out"; capture...,
        maxtsl = 5,
        coverage = 75.5,
        no_movements = true,
        specieslist = ["human", "mouse"]).exec
    # Spot-check a mix of numerical, boolean, and vector arguments.
    @test parts[findfirst(==("--inputdir"), parts) + 1] == "/data/in"
    @test parts[findfirst(==("--outputdir"), parts) + 1] == "/data/out"
    @test parts[findfirst(==("--maxtsl"), parts) + 1] == "5"
    @test parts[findfirst(==("--coverage"), parts) + 1] == "75.5"
    @test "--no_movements" in parts
    idx = findfirst(==("--specieslist"), parts)
    @test idx !== nothing
    @test parts[idx + 1] == "human,mouse"
end

@testitem "CLI boolean flags" setup = [CaptureCommand] begin
    parts = thoraxe(; no_movements = false, phylosofs = false, capture...).exec
    # Boolean flags should drop entirely when false.
    @test !("--no_movements" in parts)
    @test !("--phylosofs" in parts)
end

@testitem "CLI IO redirection" begin
    using ThorAxe

    buffer = IOBuffer()
    # Running the CLI without input data raises a missing-file error; we
    # trap it so the example stays quiet while still exercising redirection.
    err = try
        ThorAxe.thoraxe(stdout = buffer, stderr = buffer)
        nothing
    catch e
        e
    end

    @test err isa Base.ProcessFailedException
    output = String(take!(buffer))
    @test occursin("tsl.csv", output)
end

@testitem "CLI runner receives the command" setup = [CaptureCommand] begin
    cmd = thoraxe("/data/in", nothing; aligner = "/tools/ProGraphMSA", capture...)

    @test cmd isa Cmd
    @test isempty(cmd.env)
    @test cmd.exec == [
        "thoraxe",
        "--inputdir", "/data/in",
        "--aligner", "/tools/ProGraphMSA",
        "--maxtsl", "3",
        "--minlen", "4",
        "--mingenes", "1",
        "--mintranscripts", "2",
        "--coverage", "80.0",
        "--identity", "30.0",
        "--gapopen", "-10",
        "--gapextend", "-1",
        "--padding", "10",
        "--canonical_criteria", ThorAxe.THORAXE_DEFAULTS.canonical_criteria
    ]
end

@testitem "thoraxe forwards pipeline redirection" setup = [CaptureCommand] begin
    buffer = IOBuffer()
    job = thoraxe("/data/in", "/data/out";
        aligner = "/tools/ProGraphMSA",
        stdout = buffer,
        capture...)

    @test job isa Base.CmdRedirect
    @test job.handle === buffer
    @test job.cmd.exec[1:7] == [
        "thoraxe",
        "--inputdir", "/data/in",
        "--outputdir", "/data/out",
        "--aligner", "/tools/ProGraphMSA"
    ]
end

@testitem "transcript_query default command" setup = [CaptureCommand] begin
    cmd = transcript_query("MAPK8"; capture...)

    @test cmd isa Cmd
    @test isempty(cmd.env)
    @test cmd.exec == [
        "transcript_query",
        "--species", "homo_sapiens",
        "--orthology", "1:1",
        "--specieslist", "",
        "MAPK8"
    ]
end

@testitem "transcript_query keyword overrides" setup = [CaptureCommand] begin
    cmd = transcript_query("ENSG00000107643";
        species = "mus_musculus",
        orthology = "1:n",
        specieslist = ["homo_sapiens", "mus_musculus"],
        verbose = true,
        capture...)

    @test cmd.exec == [
        "transcript_query",
        "--species", "mus_musculus",
        "--orthology", "1:n",
        "--specieslist", "homo_sapiens,mus_musculus",
        "--verbose",
        "ENSG00000107643"
    ]
end

@testitem "transcript_query can omit specieslist" setup = [CaptureCommand] begin
    cmd = transcript_query("MAPK8"; specieslist = nothing, capture...)

    @test !("--specieslist" in cmd.exec)
end

@testitem "add_transcripts command" setup = [CaptureCommand] begin
    cmd = add_transcripts("custom.csv", "MAPK8/Ensembl"; verbose = true, capture...)

    @test cmd isa Cmd
    @test cmd.exec == [
        "add_transcripts",
        "--verbose",
        "custom.csv",
        "MAPK8/Ensembl"
    ]
end

@testitem "add_transcripts forwards pipeline redirection" setup = [CaptureCommand] begin
    buffer = IOBuffer()
    job = add_transcripts("custom.csv", "MAPK8/Ensembl";
        stdout = buffer,
        capture...)

    @test job isa Base.CmdRedirect
    @test job.handle === buffer
    @test job.cmd.exec == [
        "add_transcripts",
        "custom.csv",
        "MAPK8/Ensembl"
    ]
end
