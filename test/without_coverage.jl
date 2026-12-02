using PrecompileTools
using Test
using InteractiveUtils

@testset "No-coverage tests" begin
    @assert Base.JLOptions().code_coverage == 0 "These tests should be run with coverage disabled"

    push!(LOAD_PATH, @__DIR__)

    using MSort
    using AliasTables
    @static if VERSION < v"1.12.0-DEV.0"
        # These runtimes expose inference tracking, not @trace_compile.
        # Check inference directly; CLI tracing also reports the 1.2.1 baseline.
        @eval uncached_control(x) = string(x)
        Core.Compiler.Timings.reset_timings()
        Core.Compiler.__set_measure_typeinf(true)
        try
            @eval begin
                MSort.quicksort(rand(64))
                rand(AliasTable([1.0, 2.0]))
                uncached_control(1)
            end
        finally
            Core.Compiler.__set_measure_typeinf(false)
            Core.Compiler.Timings.close_current_timer()
        end
        inferred = Core.MethodInstance[]
        function collect_inferred(node)
            push!(inferred, node.mi_info.mi)
            foreach(collect_inferred, node.children)
        end
        foreach(collect_inferred, Core.Compiler.Timings._timings[1].children)
        @test any(mi -> mi.def.name == :uncached_control, inferred)
        @test !any(mi -> mi.def.module in (MSort, AliasTables), inferred)
        @test !any(mi -> mi.specTypes <: Tuple{typeof(rand), AliasTable}, inferred)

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
