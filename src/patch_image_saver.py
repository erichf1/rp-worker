#!/usr/bin/env python3
"""Patch ComfyUI-Image-Saver's WorkflowInputValue for server (multi-job) use.

WorkflowInputValue extracts a value from the submitted graph, which it reads
through ComfyUI's hidden PROMPT input. The execution cache cannot see that
dependency: the node's cache key is just its literal inputs (node_id,
input_name), so without an IS_CHANGED hook ComfyUI caches the output after
the first job on a server and every later job silently reuses the first
job's extracted values (stale A1111 metadata). Upstream defines no
IS_CHANGED anywhere in the pack.

This patch adds an IS_CHANGED classmethod returning NaN (never equal to
itself), which marks the node's output as always changed; only the tiny
metadata subgraph downstream re-executes per job. It fails the build when
the expected upstream code shape is not found, so a pack update that moves
the class surfaces here instead of silently shipping unpatched.

Usage: patch_image_saver.py [custom_nodes_dir]
"""

import glob
import sys

ANCHOR = "    def get_input_value(self, node_id: str, input_name: str,"
PATCH = '''    @classmethod
    def IS_CHANGED(cls, *args, **kwargs):
        # The extracted value comes from the submitted graph (hidden PROMPT
        # input), which the execution cache cannot see. Returning NaN marks
        # this node's output as always changed so server jobs never reuse a
        # previous job's extracted values.
        return float("NaN")

'''


def main() -> int:
    root = sys.argv[1] if len(sys.argv) > 1 else "/comfyui/custom_nodes"
    candidates = glob.glob(f"{root}/*/nodes_selectors.py")
    if len(candidates) != 1:
        print(f"expected exactly one nodes_selectors.py under {root}, found {candidates}")
        return 1
    path = candidates[0]
    source = open(path).read()
    if "class WorkflowInputValue" not in source:
        print(f"WorkflowInputValue not found in {path}")
        return 1
    if "def IS_CHANGED" in source:
        print(f"{path}: IS_CHANGED already present, nothing to do")
        return 0
    if ANCHOR not in source:
        print(f"anchor not found in {path}; upstream shape changed, review the patch")
        return 1
    patched = source.replace(ANCHOR, PATCH + ANCHOR, 1)
    compile(patched, path, "exec")
    open(path, "w").write(patched)
    print(f"{path}: WorkflowInputValue IS_CHANGED patch applied")
    return 0


if __name__ == "__main__":
    sys.exit(main())
