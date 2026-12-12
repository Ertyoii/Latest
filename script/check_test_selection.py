"""Fail if Xcode silently ignored any focused XCTest selector."""

import json
import sys


def test_cases(nodes, bundle=None):
    for node in nodes:
        if node["nodeType"] == "Unit test bundle":
            yield from test_cases(node.get("children", ()), node["name"])
        elif bundle and node["nodeType"] == "Test Case":
            yield f'{bundle}/{node["nodeIdentifier"]}'.removesuffix("()")
        else:
            yield from test_cases(node.get("children", ()), bundle)


if __name__ == "__main__":
    executed = set()
    for case in test_cases(json.load(sys.stdin)["testNodes"]):
        target, suite, _ = case.split("/", 2)
        executed.update((target, f"{target}/{suite}", case))

    missing = [name for name in sys.argv[1:] if name.removesuffix("()") not in executed]
    if missing:
        sys.exit("No test cases found in the Xcode results for " + ", ".join(missing))
