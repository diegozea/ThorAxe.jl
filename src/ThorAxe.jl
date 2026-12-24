
module ThorAxe

using CondaPkg: CondaPkg
using Downloads: Downloads
using SHA: SHA
using Scratch: @get_scratch!

export add_transcripts, thoraxe, transcript_query

# utils
# =====

"""Convert `value` to a string suitable for the CLI."""
function _stringify(x)
    if x isa AbstractVector || x isa Tuple
        return join(string.(x), ",")
    end
    return string(x)
end

"""Append CLI flags to `cmd_parts` while skipping unset values."""
function _push_option!(cmd_parts::Vector{String}, flags)
    for (flag, value) in flags
        value === nothing && continue
        if value isa Bool
            value && push!(cmd_parts, flag)
        else
            push!(cmd_parts, flag)
            push!(cmd_parts, _stringify(value))
        end
    end
    return cmd_parts
end

const _SETUP_LOCK = ReentrantLock()

"""
    ThorAxe.command_env()

Prepare the Conda environment and return a copy of the environment variables
for child processes. Call this once before starting a parallel batch and pass
the same dictionary as `env` to each call. Treat it as read-only. Prepare a
new copy after changing projects or environment variables.

The dictionary can contain credentials. Do not log it or commands built from it.
"""
function command_env()
    lock(_SETUP_LOCK) do
        return CondaPkg.activate!(copy(ENV))
    end
end

function _run_cli_command(parts::Vector{String};
        runner = run, withenv = nothing, env = nothing, dir = "", kwargs...)
    if withenv !== nothing
        env === nothing || throw(ArgumentError("Pass either env or withenv, not both."))
        return withenv(() -> runner(pipeline(Cmd(Cmd(parts); dir); kwargs...)))
    end
    env === nothing && (env = command_env())
    cmd = Cmd(Cmd(parts); env, dir)
    # Julia displays the command environment in process results and failures.
    # Clear only the command's copy. A runner may also return the command for later use.
    failure = try
        result = runner(pipeline(cmd; kwargs...))
        result isa Union{Base.Process, Base.ProcessChain} && empty!(cmd.env)
        return result
    catch err
        err isa Base.ProcessFailedException && empty!(cmd.env)
        err isa Base.IOError || rethrow()
        # Spawn errors already contain the rendered command. Keep unrelated I/O errors.
        msg = replace(err.msg, repr(cmd) => first(parts))
        msg == err.msg && rethrow()
        Base.IOError(msg, err.code)
    end
    # Throw outside the catch so the original message is absent from the exception stack.
    throw(failure)
end

# aligner management
# ==================

const ALIGNER_NAME = "ProGraphMSA"
const ALIGNER_PATH = Ref{String}()
const ALIGNER_SHIM_PATH = Ref{String}()
const ALIGNER_COMMIT = "555ccf273baa56e67ee4724565976f1184e0bbc5"
const ALIGNER_URL = "https://github.com/PhyloSofS-Team/ProGraphMSA/raw/$ALIGNER_COMMIT/bin"
const ALIGNER_SHA256 = Dict(
    "ProGraphMSA_64" => "45c03fe2e240cf94667f8d71c08e5fbd175c57ad204d45f0cb1b89aa59631f5d",
    "ProGraphMSA_32" => "7c728ee733584d7fb9f424c02fecc3452e57475d8fffb653db42319036e85398",
    "ProGraphMSA_osx" => "c3266f7691764aec727e13e880b20e55d352e020f81bf8e50ea52815f5cb9975"
)

_aligner_path(aligner_dir) = joinpath(aligner_dir, ALIGNER_NAME)

_has_whitespace(path) = occursin(r"\s", path)

function _aligner_filename()
    @static if Sys.islinux()
        if Sys.ARCH === :x86_64
            return "ProGraphMSA_64"
        elseif Sys.ARCH === :i686 || Sys.ARCH === :i386
            return "ProGraphMSA_32"
        end
    elseif Sys.isapple()
        if Sys.ARCH === :x86_64
            return "ProGraphMSA_osx"
        end
    end
    throw(ErrorException("ProGraphMSA can not be installed on $(Sys.KERNEL) $(Sys.ARCH)."))
end

function _verify_aligner(path, filename)
    expected = ALIGNER_SHA256[filename]
    actual = bytes2hex(open(SHA.sha256, path))
    if actual != expected
        throw(ErrorException("Downloaded ProGraphMSA checksum mismatch for $filename: expected $expected, got $actual."))
    end
    return nothing
end

function _download_aligner(aligner_dir, filename)
    mkpath(aligner_dir)
    aligner = _aligner_path(aligner_dir)
    downloaded = tempname(aligner_dir)
    try
        Downloads.download("$ALIGNER_URL/$filename", downloaded)
        _verify_aligner(downloaded, filename)
        chmod(downloaded, 0o755)
        mv(downloaded, aligner; force = true)
    finally
        isfile(downloaded) && rm(downloaded; force = true)
    end
    return aligner
end

function get_aligner(aligner_dir)
    filename = _aligner_filename()
    aligner = _aligner_path(aligner_dir)
    if isfile(aligner)
        try
            _verify_aligner(aligner, filename)
        catch
            rm(aligner; force = true)
            return _download_aligner(aligner_dir, filename)
        end
        chmod(aligner, 0o755)
        return aligner
    end
    return _download_aligner(aligner_dir, filename)
end

function _space_safe_aligner_path(aligner)
    !_has_whitespace(aligner) && return aligner
    if isassigned(ALIGNER_SHIM_PATH) && isfile(ALIGNER_SHIM_PATH[])
        return ALIGNER_SHIM_PATH[]
    end
    tmp = tempdir()
    base = isdir("/tmp") && !_has_whitespace("/tmp") ? "/tmp" : tmp
    if _has_whitespace(base)
        throw(ErrorException("Default ProGraphMSA path contains whitespace and no whitespace-free temporary directory is available. Pass an explicit `aligner` path."))
    end
    shim_dir = mktempdir(base; prefix = "thoraxe-aligner-")
    shim = joinpath(shim_dir, ALIGNER_NAME)
    try
        symlink(aligner, shim)
    catch
        cp(aligner, shim; force = true)
        chmod(shim, 0o755)
    end
    ALIGNER_SHIM_PATH[] = shim
    return shim
end

function aligner_executable()
    lock(_SETUP_LOCK) do
        return _space_safe_aligner_path(get_aligner(ALIGNER_PATH[]))
    end
end

# thoraxe
# =======

const DEFAULT_CANONICAL_CRITERIA = "MinimumConservation,MinimumTranscriptWeightedConservation,MeanTranscriptWeightedConservation,TranscriptLength,TSL"

# Centralise the defaults so the docstring and the CLI builder stay in sync.
const THORAXE_DEFAULTS = (
    aligner = nothing,
    maxtsl = 3,
    minlen = 4,
    mingenes = 1,
    mintranscripts = 2,
    coverage = 80.0,
    identity = 30.0,
    gapopen = -10,
    gapextend = -1,
    rescue_unaligned_subexons = false,
    padding = 10,
    phylosofs = false,
    no_movements = false,
    no_disintegration = false,
    plot_chimerics = false,
    specieslist = nothing,
    canonical_criteria = DEFAULT_CANONICAL_CRITERIA
)

"""
    thoraxe([inputdir[, outputdir]]; kwargs...)

Run `thoraxe` from Julia. Positional arguments match the thoraxe CLI ones:

  * `inputdir` : input directory. The input folder should have an Ensembl subfolder as the 
    generated by `transcript_query`, defaults to $(repr(".")))
  * `outputdir` : target directory, defaults to an empty string so `thoraxe` reuses the 
    input folder.

The following keyword arguments are available (with their respective default values in 
parentheses):

  * `aligner`: path to ProGraphMSA (defaults to the executable downloaded into the package scratch directory).
  * `maxtsl`: maximum Transcript Support Level (TSL) to use when TSL is available for a 
    transcript ($(repr(THORAXE_DEFAULTS.maxtsl))).
  * `minlen`: minimum exon length ($(repr(THORAXE_DEFAULTS.minlen))).
  * `mingenes`: minimum number of genes to consider a path in the 
    splice graph ($(repr(THORAXE_DEFAULTS.mingenes))).
  * `mintranscripts`: minimum number of transcripts to consider a path in the 
    splice graph ($(repr(THORAXE_DEFAULTS.mintranscripts))).
  * `coverage`: minimum alignment coverage of the shorter exon to include both exons in 
    the same cluster ($(repr(THORAXE_DEFAULTS.coverage))).
  * `identity`: minimum percent identity to include exons in the same 
    cluster ($(repr(THORAXE_DEFAULTS.identity))).
  * `gapopen` : penalty for a gap opening ($(repr(THORAXE_DEFAULTS.gapopen))).
  * `gapextend`: penalty for gap extensions ($(repr(THORAXE_DEFAULTS.gapextend))).
  * `rescue_unaligned_subexons`: enable sub-exon rescue. The sub-exons that do not align 
    against any other are deleted from their cluster, and they could be reassigned during 
    the sub-exon rescue phase. By default, they are kept into their original 
    exon cluster. ($(repr(THORAXE_DEFAULTS.rescue_unaligned_subexons))).
  * `padding`: length of padding, Xs, in the chimeric 
    alignment ($(repr(THORAXE_DEFAULTS.padding))).
  * `phylosofs`: save inputs to run PhyloSofS in the `phylosofs` 
    folder ($(repr(THORAXE_DEFAULTS.phylosofs))).
  * `no_movements`: do not move one/two residue 
    sub-exon blocks ($(repr(THORAXE_DEFAULTS.no_movements))).
  * `no_disintegration`: do not disintegrate one-residue-length 
    s-exons ($(repr(THORAXE_DEFAULTS.no_disintegration))).
  * `plot_chimerics`: save plotly/html plot for the chimeric alignments in 
    the `_intermediate` folder ($(repr(THORAXE_DEFAULTS.plot_chimerics))).
  * `specieslist`: it could be a list of more than one species separated by commas and 
    without spaces, e.g. homo_sapiens,mus_musculus, or a single file with the species
    list (one species per line). If nothing is indicated, all the available species
    are used ($(repr(THORAXE_DEFAULTS.specieslist))).
  * `canonical_criteria`: list of column names of the path_table separated by commas used 
    to sort the row. If nothing is indicated, 
    the following list is used: $(repr(DEFAULT_CANONICAL_CRITERIA))

Use `dir` to set the child process's working directory. To reuse an environment,
pass `env` from [`ThorAxe.command_env`](@ref). Other keywords such as `stdout` and
`stderr` are forwarded to `Base.pipeline`.
"""
function thoraxe(inputdir::AbstractString = ".",
        outputdir::Union{Nothing, AbstractString} = "";
        aligner::Union{Nothing, AbstractString} = nothing,
        maxtsl::Integer = THORAXE_DEFAULTS.maxtsl,
        minlen::Integer = THORAXE_DEFAULTS.minlen,
        mingenes::Integer = THORAXE_DEFAULTS.mingenes,
        mintranscripts::Integer = THORAXE_DEFAULTS.mintranscripts,
        coverage::Real = THORAXE_DEFAULTS.coverage,
        identity::Real = THORAXE_DEFAULTS.identity,
        gapopen::Integer = THORAXE_DEFAULTS.gapopen,
        gapextend::Integer = THORAXE_DEFAULTS.gapextend,
        rescue_unaligned_subexons::Bool = THORAXE_DEFAULTS.rescue_unaligned_subexons,
        padding::Integer = THORAXE_DEFAULTS.padding,
        phylosofs::Bool = THORAXE_DEFAULTS.phylosofs,
        no_movements::Bool = THORAXE_DEFAULTS.no_movements,
        no_disintegration::Bool = THORAXE_DEFAULTS.no_disintegration,
        plot_chimerics::Bool = THORAXE_DEFAULTS.plot_chimerics,
        specieslist::Union{Nothing, AbstractString, AbstractVector{<:AbstractString}} = THORAXE_DEFAULTS.specieslist,
        canonical_criteria::Union{
            Nothing, AbstractString, AbstractVector{<:AbstractString}} = THORAXE_DEFAULTS.canonical_criteria,
        kwargs...)
    # Structured as a tuple so ordering matches the CLI help output.
    aligner === nothing && (aligner = aligner_executable())
    flags = (
        "--inputdir" => inputdir,
        "--outputdir" => outputdir,
        "--aligner" => aligner,
        "--maxtsl" => maxtsl,
        "--minlen" => minlen,
        "--mingenes" => mingenes,
        "--mintranscripts" => mintranscripts,
        "--coverage" => coverage,
        "--identity" => identity,
        "--gapopen" => gapopen,
        "--gapextend" => gapextend,
        "--rescue_unaligned_subexons" => rescue_unaligned_subexons,
        "--padding" => padding,
        "--phylosofs" => phylosofs,
        "--no_movements" => no_movements,
        "--no_disintegration" => no_disintegration,
        "--plot_chimerics" => plot_chimerics,
        "--specieslist" => specieslist,
        "--canonical_criteria" => canonical_criteria
    )
    cmd_parts = String["thoraxe"]
    _push_option!(cmd_parts, flags)
    return _run_cli_command(cmd_parts; kwargs...)
end

# transcript_query
# ================

const TRANSCRIPT_QUERY_DEFAULTS = (
    species = "homo_sapiens",
    orthology = "1:1",
    specieslist = "",
    verbose = false
)

"""
    transcript_query(genename; kwargs...)

Run `transcript_query` from Julia. The positional argument is:

  * `genename`: gene name in Ensembl, e.g. `MAPK8`, or an Ensembl stable ID without
    a version suffix, e.g. `ENSG00000107643`.

The following keyword arguments are available:

  * `species`: species to look for the gene name ($(repr(TRANSCRIPT_QUERY_DEFAULTS.species))).
  * `orthology`: orthology relationship to use, such as `1:1`, `1:n`, or `m:n`
    ($(repr(TRANSCRIPT_QUERY_DEFAULTS.orthology))).
  * `specieslist`: comma-separated species list, vector of species names, path to a
    species-list file, or `nothing` to omit the CLI option
    ($(repr(TRANSCRIPT_QUERY_DEFAULTS.specieslist))).
  * `verbose`: print detailed progress ($(repr(TRANSCRIPT_QUERY_DEFAULTS.verbose))).

Use `dir` to set the child process's working directory. To reuse an environment,
pass `env` from [`ThorAxe.command_env`](@ref). Other keywords such as `stdout` and
`stderr` are forwarded to `Base.pipeline`.
"""
function transcript_query(genename::AbstractString;
        species::AbstractString = TRANSCRIPT_QUERY_DEFAULTS.species,
        orthology::AbstractString = TRANSCRIPT_QUERY_DEFAULTS.orthology,
        specieslist::Union{
            Nothing, AbstractString, AbstractVector{<:AbstractString}} = TRANSCRIPT_QUERY_DEFAULTS.specieslist,
        verbose::Bool = TRANSCRIPT_QUERY_DEFAULTS.verbose,
        kwargs...)
    flags = (
        "--species" => species,
        "--orthology" => orthology,
        "--specieslist" => specieslist,
        "--verbose" => verbose
    )
    cmd_parts = String["transcript_query"]
    _push_option!(cmd_parts, flags)
    push!(cmd_parts, genename)
    return _run_cli_command(cmd_parts; kwargs...)
end

# add_transcripts
# ===============

const ADD_TRANSCRIPTS_DEFAULTS = (
    verbose = false,
)

"""
    add_transcripts(input, ensembl; kwargs...)

Run `add_transcripts` from Julia. Positional arguments match the CLI ones:

  * `input`: input CSV containing transcript data.
  * `ensembl`: path to the Ensembl directory previously created by `transcript_query`.

The following keyword argument is available:

  * `verbose`: print detailed progress ($(repr(ADD_TRANSCRIPTS_DEFAULTS.verbose))).

Use `dir` to set the child process's working directory. To reuse an environment,
pass `env` from [`ThorAxe.command_env`](@ref). Other keywords such as `stdout` and
`stderr` are forwarded to `Base.pipeline`.
"""
function add_transcripts(input::AbstractString, ensembl::AbstractString;
        verbose::Bool = ADD_TRANSCRIPTS_DEFAULTS.verbose,
        kwargs...)
    cmd_parts = String["add_transcripts"]
    _push_option!(cmd_parts, ("--verbose" => verbose,))
    push!(cmd_parts, input, ensembl)
    return _run_cli_command(cmd_parts; kwargs...)
end

function __init__()
    ALIGNER_PATH[] = @get_scratch!("aligner")
    return nothing
end

end # module
