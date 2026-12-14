"""A module extension that generates @tool_data with one versioned file."""

def _tool_data_repo_impl(repository_ctx):
    repository_ctx.file("version.txt", "tool version {}\n".format(repository_ctx.attr.version))
    repository_ctx.file("BUILD.bazel", 'exports_files(["version.txt"])\n')

_tool_data_repo = repository_rule(
    implementation = _tool_data_repo_impl,
    attrs = {"version": attr.string(mandatory = True)},
)

def _tool_data_impl(module_ctx):
    versions = [tag.version for mod in module_ctx.modules for tag in mod.tags.version]
    _tool_data_repo(name = "tool_data", version = versions[0])

tool_data = module_extension(
    implementation = _tool_data_impl,
    tag_classes = {"version": tag_class(attrs = {"version": attr.string(mandatory = True)})},
)
