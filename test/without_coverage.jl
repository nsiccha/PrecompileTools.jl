using PrecompileTools
using Test
using InteractiveUtils

@testset "No-coverage tests" begin
    @assert Base.JLOptions().code_coverage == 0 "These tests should be run with coverage disabled"

    push!(LOAD_PATH, @__DIR__)

    using MSort
    using AliasTables
    @static if VERSION < v"1.12.0-DEV.0"
        # @trace_compile is unavailable on these runtimes. Trace a fresh
        # process and inspect the same fixture calls for cache misses.
        mktemp() do trace, io
            close(io)
            script = """
                push!(LOAD_PATH, $(repr(@__DIR__)))
                using MSort, AliasTables
                MSort.quicksort(rand(64))
                rand(AliasTable([1.0, 2.0]))
                """
            run(`$(Base.julia_cmd()) --startup-file=no --project=$(dirname(Base.active_project())) --trace-compile=$trace -e $script`)
            missed = filter(line -> occursin(r"MSort\.|AliasTables\.", line), readlines(trace))
            @test missed == String[]
        end
    else
        x = rand(64)
        pipe = Pipe()
        oldstderr = stderr
        redirect_stderr(pipe)
        @trace_compile begin
            @eval begin
                MSort.quicksort($x)
                at = AliasTable([1.0, 2.0])
                rand(at)
            end
        end
        close(pipe.in)
        redirect_stderr(oldstderr)
        str = read(pipe.out, String)
        @test isempty(str)

    end

    pop!(LOAD_PATH)
end
