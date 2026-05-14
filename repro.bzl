"""Starlark rules that exhibit the linkInputDirectories aliasing bug.

`triple_tree_producer` mimics the layout that `rules_android`'s
`aar_import` produces: one action declares three sibling tree artifacts
under a shared parent. With `worker.linkInputDirectories: true` on the
BuildFarm worker, all three tree-artifact leaves end up symlinked to
the same CAS-cached inode, the action's writes are aliased together,
and the consumer sees the union of all three trees in any one of them.

`probe_tree` is a consumer that takes one tree as input and lists its
contents — that's how the contamination becomes visible.
"""

def _triple_tree_impl(ctx):
    label = ctx.label.name
    resources = ctx.actions.declare_directory("_aar/unzipped/resources/" + label)
    assets = ctx.actions.declare_directory("_aar/unzipped/assets/" + label)
    jars = ctx.actions.declare_directory("_aar/unzipped/jars/" + label)
    ctx.actions.run_shell(
        outputs = [resources, assets, jars],
        command = """
            # Dump the on-disk type/mode/inode of each output dir to
            # stderr before writing, so the bug is visible in the action
            # log even if the writes themselves silently succeed (or
            # fail uniformly on rootless containers).
            {{
              for d in '{r}' '{a}' '{j}'; do
                stat -c '%n type=%F mode=%A inode=%i' "$d"
              done
            }} 1>&2
            set -e
            echo R > '{r}/marker_resources'
            echo A > '{a}/empty_asset_generated_by_bazel~'
            echo J > '{j}/classes.jar'
        """.format(r = resources.path, a = assets.path, j = jars.path),
        mnemonic = "TripleTreeExtract",
    )
    return [
        DefaultInfo(files = depset([resources, assets, jars])),
        OutputGroupInfo(
            resources = depset([resources]),
            assets = depset([assets]),
            jars = depset([jars]),
        ),
    ]

triple_tree_producer = rule(implementation = _triple_tree_impl)

def _probe_impl(ctx):
    src = ctx.attr.src
    group = ctx.attr.output_group
    tree = src[OutputGroupInfo][group].to_list()[0]
    out = ctx.actions.declare_file(ctx.label.name + ".listing")
    ctx.actions.run_shell(
        inputs = [tree],
        outputs = [out],
        command = """
            set -e
            d='{d}'
            {{
              echo '=== declared input path ==='
              echo "$d"
              echo
              echo '=== find under declared input ==='
              find "$d" -printf '%y %p\\n' 2>&1 | sort
            }} > '{o}' 2>&1
        """.format(d = tree.path, o = out.path),
        mnemonic = "ProbeInput",
    )
    return [DefaultInfo(files = depset([out]))]

probe_tree = rule(
    implementation = _probe_impl,
    attrs = {
        "src": attr.label(providers = [OutputGroupInfo]),
        "output_group": attr.string(mandatory = True),
    },
)
