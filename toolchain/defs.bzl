"""A toolchain that carries one data file, and a rule that reads it through toolchain resolution."""

TOOLCHAIN_TYPE = "//toolchain:toolchain_type"

def _demo_toolchain_impl(ctx):
    return [platform_common.ToolchainInfo(data = ctx.file.data)]

demo_toolchain = rule(
    implementation = _demo_toolchain_impl,
    attrs = {"data": attr.label(allow_single_file = True, mandatory = True)},
)

def _reader_impl(ctx):
    data = ctx.toolchains[TOOLCHAIN_TYPE].data
    out = ctx.actions.declare_file(ctx.label.name + ".txt")
    ctx.actions.run_shell(
        inputs = [data],
        outputs = [out],
        command = "cp '{}' '{}'".format(data.path, out.path),
    )
    return [DefaultInfo(files = depset([out]))]

# The reader has no label attribute that points at the toolchain. It depends on it only
# through `toolchains`, so `bazel query` shows no edge to //toolchain:demo_toolchain_impl.
reader = rule(
    implementation = _reader_impl,
    toolchains = [TOOLCHAIN_TYPE],
)
