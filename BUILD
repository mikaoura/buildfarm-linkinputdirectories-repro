load(":repro.bzl", "probe_tree", "triple_tree_producer")

triple_tree_producer(
    name = "lib_foo",
)

probe_tree(
    name = "probe_resources",
    src = ":lib_foo",
    output_group = "resources",
)
