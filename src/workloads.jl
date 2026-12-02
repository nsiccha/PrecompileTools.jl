const newly_inferred = Any[]   # only used to support verbose[]; the runtime requires a Vector{Any}

function workload_enabled(mod::Module)
    enabled || return false
    try
        return load_preference(mod, "precompile_workload", true)::Bool
    catch
        true
    end
end

@noinline is_generating_output() = ccall(:jl_generating_output, Cint, ()) == 1

# The internals used below changed during Julia 1.12 development. If one is missing, as can
# happen when bisecting Julia, the workload still runs but its callees may not be cached.
macro latestworld_if_toplevel()
    isdefined(Core, Symbol("@latestworld")) || return nothing
    Expr(Symbol("latestworld-if-toplevel"))
end

# Julia 1.10 and 1.11 expose inference timing trees instead of the tagging
# interface introduced in Julia 1.12. Keep that compiler boundary here; the
# workload macros, preferences, and timing output are shared across versions.
@static if VERSION < v"1.12.0-DEV.0"
    function tag_newly_inferred_enable()
        Core.Compiler.Timings.reset_timings()
        Core.Compiler.__set_measure_typeinf(true)
        return nothing
    end

    function tag_newly_inferred_disable()
        Core.Compiler.__set_measure_typeinf(false)
        Core.Compiler.Timings.close_current_timer()
        for root in Core.Compiler.Timings._timings[1].children
            precompile_mi(root.mi_info.mi)
            precompile_missing_backedges(root)
        end
        return nothing
    end

    # A callee without a backedge cannot be reached from its precompiled root
    # by Julia's serializer (JuliaLang/julia#49617).
    function precompile_missing_backedges(node)
        parent = node.mi_info.mi
        for child in node.children
            mi = child.mi_info.mi
            if !(isdefined(mi, :backedges) && parent in mi.backedges)
                precompile_mi(mi)
            end
            precompile_missing_backedges(child)
        end
        return nothing
    end
else
    function tag_newly_inferred_enable()
        try
            ccall(:jl_tag_newly_inferred_enable, Cvoid, ())
        catch err
            @warn "PrecompileTools does not support this Julia build, so workloads may not be fully precompiled" exception=err maxlog=1
            return nothing
        end
        if !Base.generating_output()   # for verbose[]
            ccall(:jl_set_newly_inferred, Cvoid, (Any,), newly_inferred)
        end
    end
    function tag_newly_inferred_disable()
        try
            ccall(:jl_tag_newly_inferred_disable, Cvoid, ())
        catch
            return nothing   # enabling failed too, and already warned
        end
        if !Base.generating_output()   # for verbose[]
            ccall(:jl_set_newly_inferred, Cvoid, (Any,), nothing)
        end
        if verbose[]
            for ci in newly_inferred
                ci isa Core.CodeInstance || continue
                println(ci.def)
            end
        end
        return nothing
    end

end

function print_timed(t0::UInt64, label::String)
    println(lpad(round(Int, (time_ns() - t0) / 1e6), 8), " ms  ", label)
end

function statement_label(@nospecialize(arg))
    lines = split(string(arg isa Expr ? Base.remove_linenums!(copy(arg)) : arg), '\n')
    return length(lines) == 1 ? String(lines[1]) : string(rstrip(lines[1]), " …")
end

# wrap each top-level statement of a workload so its time is printed after it runs
function time_statements(ex::Expr)
    ex.head === :block || return ex
    t0 = gensym("t0")
    args = Any[]
    for arg in ex.args
        if arg isa LineNumberNode
            push!(args, arg)
        else
            push!(args, :($t0 = time_ns()), arg, :($print_timed($t0, $(statement_label(arg)))))
        end
    end
    return Expr(:block, args...)
end

"""
    @compile_workload f(args...)

`precompile` (and save in the `compile_workload` file) any method-calls that occur inside the expression. All calls (direct or indirect) inside a
`@compile_workload` block will be cached.

`@compile_workload` has three key features:

1. code inside runs only when the package is being precompiled (i.e., a `*.ji`
   precompile `compile_workload` file is being written)
2. the interpreter is disabled, ensuring your calls will be compiled
3. both direct and indirect callees will be precompiled, even for methods defined in other packages
   and even for runtime-dispatched callees (requires Julia 1.8 and above).

!!! note
    For comprehensive precompilation, ensure the first usage of a given method/argument-type combination
    occurs inside `@compile_workload`.

    In detail: runtime-dispatched callees are captured only when type-inference is executed, and they
    are inferred only on first usage. Inferrable calls that trace back to a method defined in your package,
    and their *inferrable* callees, will be precompiled regardless of "ownership" of the callees
    (Julia 1.8 and higher).

    Consequently, this recommendation matters only for:

        - direct calls to methods defined in Base or other packages OR
        - indirect runtime-dispatched calls to such methods.
"""
macro compile_workload(ex::Expr)
    local iscompiling = :($PrecompileTools.is_generating_output() && $PrecompileTools.workload_enabled(@__MODULE__))
    # the workload runs in the process that expands it, so the variable can be read here
    if Base.get_bool_env("PRECOMPILETOOLS_TIMING", false)
        ex = :(@time $(string(__module__, " @compile_workload")) $(esc(time_statements(ex))))
    else
        ex = esc(ex)
    end
    barrier = VERSION < v"1.12.0-DEV.0" ? :(Base.Experimental.@force_compile) : :($PrecompileTools.@latestworld_if_toplevel)
    ex = quote
        begin
            $barrier  # block inference from proceeding beyond this point (xref https://github.com/JuliaLang/julia/issues/57957)
            $ex
        end
    end
    ex = quote
        $PrecompileTools.tag_newly_inferred_enable()
        try
            $ex
        finally
            $PrecompileTools.tag_newly_inferred_disable()
        end
    end
    return quote
        if $iscompiling || $PrecompileTools.verbose[]
            $ex
        end
    end
end

"""
    @setup_workload begin
        vars = ...
        ⋮
    end

Run the code block only during package precompilation. `@setup_workload` is often used in combination
with [`@compile_workload`](@ref), for example:

    @setup_workload begin
        vars = ...
        @compile_workload begin
            y = f(vars...)
            g(y)
            ⋮
        end
    end

`@setup_workload` does not force compilation (though it may happen anyway) nor intentionally capture
runtime dispatches (though they will be precompiled anyway if the runtime-callee is for a method belonging
to your package).
"""
macro setup_workload(ex::Expr)
    local iscompiling = :((ccall(:jl_generating_output, Cint, ()) == 1 && $PrecompileTools.workload_enabled(@__MODULE__)))
    # Ideally we'd like a `let` around this to prevent namespace pollution, but that seem to
    # trigger inference & codegen in undesirable ways (see #16).
    return quote
        if $iscompiling || $PrecompileTools.verbose[]
            let
                $PrecompileTools.@latestworld_if_toplevel  # block inference from proceeding beyond this point (xref https://github.com/JuliaLang/julia/issues/57957)
                $(esc(ex))
            end
        end
    end
end
