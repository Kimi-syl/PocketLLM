"""Install the PocketMoE hooks into a dedicated checkout of the pinned backend."""
import argparse
from pathlib import Path
import shutil
import subprocess

PIN = "9835ebd03ce75497e8c6ab04397d1ef4a5c47ebe"
HERE = Path(__file__).resolve().parent
CPU = "ggml/src/ggml-cpu/ggml-cpu.c"
CACHE = "src/llama-moe-cache.cpp"


def replace_once(src, anchor, replacement):
    if src.count(anchor) != 1:
        raise ValueError(f"unexpected backend source near {anchor!r}")
    return src.replace(anchor, replacement)


def cache_source(src):
    src = replace_once(src, '#include "llama-moe-cache.h"',
                       '#include "llama-moe-cache.h"\n#include "pocket-residency.hpp"')
    src = replace_once(src, "const int32_t s = victim(il);",
                       "const int32_t s = pocket_moe::eviction_slot(*this, il);")
    # Do not page in an entire arbitrary list of experts at startup on iPad.
    # An explicit LLAMA_MOE_CACHE_WARMUP=1 still enables the original warmup.
    return replace_once(src, 'if (env_warmup != nullptr && *env_warmup',
                        'if (env_warmup == nullptr) return;\n        if (*env_warmup')


def replay_header(src, dest):
    # Compile the actual pinned planner twice, including all its deduplication,
    # clock and slot protection logic. No copied implementation in this repo.
    def planner(source):
        return source[source.index("struct moe_cache_lru {"):source.index("using llama_moe_cache_scales")]
    dest.write_bytes((planner(src) + "\n" +
                      planner(cache_source(src)).replace("struct moe_cache_lru {",
                                                         "struct pocket_cache {")).encode())


def install(tree, replay=None):
    def git(*args):
        return subprocess.check_output(["git", "-C", str(tree), *args]).decode("utf-8")

    if git("rev-parse", "HEAD").strip() != PIN:
        raise ValueError(f"expected llama.cpp at {PIN}")
    cache = git("show", f"HEAD:{CACHE}")
    if replay:
        replay_header(cache, replay)
        return
    cpu = git("show", f"HEAD:{CPU}")
    anchor = "    if (ith == 0) {\n        // initialize matrix_row_counts"
    patched = replace_once(cpu, anchor, '#include "pocket-decode.inc"\n\n' + anchor)
    files = {CPU: (cpu, patched), CACHE: (cache, cache_source(cache))}
    headers = {"ggml/src/ggml-cpu/pocket-decode.inc": "cpu-decode.inc",
               "src/pocket-residency.hpp": "residency.hpp"}
    # A cached build can already contain these exact edits. Do not overwrite
    # unrelated source changes in a developer checkout.
    for name, (base, changed) in files.items():
        if (tree / name).read_text(encoding="utf-8") not in (base, changed):
            raise ValueError(f"local edits in {name}, use a clean checkout")
    header_owners = {
        "ggml/src/ggml-cpu/pocket-decode.inc": CPU,
        "src/pocket-residency.hpp": CACHE,
    }
    for name, source in headers.items():
        if not (tree / name).exists() or (tree / name).read_bytes() != (HERE / source).read_bytes():
            shutil.copyfile(HERE / source, tree / name)
            owner = tree / header_owners[name]
            if owner.exists():
                owner.touch()
    for name, (_, changed) in files.items():
        if (tree / name).read_text(encoding="utf-8") != changed:
            (tree / name).write_bytes(changed.encode())


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("tree", type=Path)
    parser.add_argument("--replay-header", type=Path, help="Only generate the two standalone planners")
    args = parser.parse_args()
    install(args.tree.resolve(), args.replay_header)
