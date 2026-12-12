#!/usr/bin/env python3
"""Validate recorded measurements without treating missing evidence as zero."""

import argparse
import math
from pathlib import Path
import re
from statistics import median
import sys


COMPLEXITY_BUDGETS = {
    "app_data_store_update_batch": 40,
    "app_data_store_first_result": 40,
    "update_result_acceptance_overlap": 40,
    "app_list_snapshot_build_and_lookup": 12,
    "app_list_search_refilter": 160,
    "app_list_search_full_rebuild": 360,
    "version_comparison_repeated_parse": 75,
    "release_notes_markup_parse_and_render": 160,
    "release_notes_irregular_markdown": 8,
    "release_notes_persistent_cache_read": 45,
    "update_repository_catalog_decode": 550,
    "update_repository_compact_index_decode": 180,
    "update_repository_entry_metadata_and_matching": 280,
    "update_repository_lazy_metadata_and_matching": 15,
    "bundle_collection_path_filtering": 170,
    # Sleeping child tasks measure scheduler overhead, not network latency.
    "update_check_scheduler_fixture": 120,
}
# Fixed-size fixtures must still finish the work they time. A dropped row,
# failed cache read, or cancelled batch can otherwise look like a speedup.
COMPLEXITY_WORK_PER_SAMPLE = {
    "app_data_store_update_batch": 1_000,
    "app_data_store_first_result": 250,
    "app_list_snapshot_build_and_lookup": 293_639,  # rows plus 400 lookup positions
    "app_list_checking_snapshot": 1_500 + 1,
    "app_list_search_refilter": 2_438,
    "app_list_search_full_rebuild": 2_438,
    "app_list_search_typing": 21_783,
    "app_list_search_offscreen": 21_783,
    "app_list_incremental_offscreen": 250,
    "app_list_search_multilingual": 14 * 30,
    "bundle_collection_changed_metadata": 250,
    "bundle_collection_path_filtering": 250,
    "inventory_preview_to_snapshot": 251,
    "scan_search_and_select": 12,
    "release_notes_stream_512k": 512 * 1024,
    "release_notes_entity_decode": 34 * 1_000,
    "release_notes_article_selection": 182,
    "release_notes_link_selection": 498,
    "release_notes_plain_text": 53_559,  # 300 sections with three changes each
    "release_notes_web_document": 114_692,  # 1,000 mixed-style runs and 250 links
    "release_notes_markup_parse_and_render": 180,
    "release_notes_irregular_markdown": 1_025 + 1_030,
    "release_notes_prepare_bullets_250": 15_650,
    "release_notes_prepare_plain_250": 16_890,
    "release_notes_empty_offscreen": 1,
    "release_notes_mixed_code_50": 47 * 50,
    "release_notes_mixed_code_500": 47 * 500,
    "release_notes_persistent_cache_read": 100 * 4096,
    "release_notes_persistent_cache_write": 10 * 4096,
    "release_notes_persistent_cache_eviction": 10 * 4096,
    "update_repository_changed_catalog_cache_miss": 1,
    "update_repository_same_size_catalog_cache_miss": 1,
    "update_repository_warm_catalog_load": 4_168,
    "update_repository_catalog_decode": 4_168 * 2,
    "update_repository_compact_index_decode": 4_168 * 2,
    "update_repository_entry_metadata_and_matching": 39_790,
    "update_repository_lazy_metadata_and_matching": 18_180,
    "update_check_cached_batch": sum(range(500)),
    "update_check_local_scan": 500,
    "update_check_scheduler_fixture": sum(range(120)),
    "update_result_acceptance_overlap": 100,
    "update_progress_burst": 1_000,
    "version_comparison_repeated_parse": 80_000,
    "version_metadata_parse": 14_890,
    "version_vendor_metadata_parse": 22_057,
}
APP_BUDGETS = {
    "cold_launch_to_populated_sidebar_fixture": ("p50_ms", 65),
    "selection_to_detail": ("p95_ms", 8),
    "selection_to_render_memory": ("p95_ms", 16),
    "selection_to_render_disk": ("p95_ms", 50),
    "selection_to_render_cold": ("p95_ms", 100),
}
COMPARISON_LIMITS = {
    "cold_launch_to_populated_sidebar_fixture": ("p50_ms", 1.15),
    "selection_to_detail": ("p95_ms", 1.20),
}
RUNTIME_WARNINGS = (
    "reentrant operation in its NSTableView delegate",
    "Publishing changes from within view updates",
)


def records(path, prefix):
    result = {}
    for line in path.read_text().splitlines():
        fields = line.split()
        # Existing same-hardware originals remain usable after the suite rename.
        if not fields or fields[0] not in (prefix, prefix.replace("APP_", "MIGRATION_")):
            continue
        values = {}
        for field in fields[1:]:
            key, separator, value = field.partition("=")
            if not separator:
                continue
            if key in values:
                raise ValueError(f"{path}: duplicate {prefix} field: {key}")
            values[key] = value
        name = values.get("name")
        if not name or name in result:
            raise ValueError(f"{path}: missing or duplicate {prefix} name: {name}")
        result[name] = values
    return result


def measurement(data, name, statistic, *, allow_negative=False):
    try:
        value = float(data[name][statistic])
    except (KeyError, ValueError):
        raise ValueError(f"missing or invalid measurement: {name}.{statistic}") from None
    if not math.isfinite(value) or (value < 0 and not allow_negative):
        raise ValueError(f"invalid measurement: {name}.{statistic}={value}")
    return value


def runtime_warnings(log):
    # read_text raises when the log is absent; absence never establishes a pass.
    return sum(any(warning in line for warning in RUNTIME_WARNINGS)
               for line in log.read_text().splitlines())


def complexity_records(report):
    headers = [line for line in report.read_text().splitlines()
               if line.startswith("BENCHMARK_CONFIGURATION ")]
    if headers != ["BENCHMARK_CONFIGURATION configuration=Release samples=30"]:
        raise ValueError(f"{report}: expected one Release run with 30 samples")
    data = records(report, "BENCHMARK")
    for name in data:
        if measurement(data, name, "iterations") != 30:
            raise ValueError(f"expected 30 samples for {name}")
        checksum = measurement(data, name, "checksum")
        if not checksum.is_integer() or checksum <= 0:
            raise ValueError(f"invalid workload checksum for {name}")
        low, average, middle, p95, high = (
            measurement(data, name, field)
            for field in ("min_ms", "avg_ms", "median_ms", "p95_ms", "max_ms")
        )
        if not (low <= middle <= p95 <= high and low <= average <= high):
            raise ValueError(f"inconsistent statistics for {name}")
    for name, expected in COMPLEXITY_WORK_PER_SAMPLE.items():
        if measurement(data, name, "checksum") != expected * 30:
            raise ValueError(f"incomplete or changed workload for {name}")
    return data


def compare_complexity(baseline, candidate):
    """Summarize independent runs. Never pool medians or compare different work."""
    if not baseline or len(baseline) != len(candidate):
        raise ValueError("provide an equal number of baseline and candidate reports")
    paths = baseline + candidate
    if len({path.resolve() for path in paths}) != len(paths):
        raise ValueError("each run needs a distinct report")
    before, after = ([complexity_records(path) for path in group]
                     for group in (baseline, candidate))
    reference = before[0]
    for run in before + after:
        if run.keys() != reference.keys() or any(
                run[name]["checksum"] != row["checksum"] for name, row in reference.items()):
            raise ValueError("benchmark names or workload checksums differ between runs")
    print(f"{len(before)} pairs, median_ms per run, median [min, max] across runs")
    for name in reference:
        old, new = ([measurement(run, name, "median_ms") for run in group]
                    for group in (before, after))
        if min(old + new) <= 0:
            raise ValueError(f"unmeasurable median for {name}")
        print(f"{name:48} {median(old):8.3f} [{min(old):.3f}, {max(old):.3f}] -> "
              f"{median(new):8.3f} [{min(new):.3f}, {max(new):.3f}] "
              f"{100 * (median(new) / median(old) - 1):+.2f}%")


def check(mode, report, *, log=None, baseline=None):
    failures = []

    def ceiling(name, observed, maximum):
        passed = observed <= maximum
        print(f"{mode.upper()} GATE {'PASS' if passed else 'FAIL'} "
              f"name={name} observed={observed:.3f} maximum={maximum:.3f}")
        if not passed:
            failures.append(name)

    data = complexity_records(report) if mode == "complexity" else records(report, "APP_BENCHMARK")
    if mode == "complexity":
        for name, budget in COMPLEXITY_BUDGETS.items():
            ceiling(name, measurement(data, name, "p95_ms"), budget)
        for candidate, control, ratio in (
            ("app_list_search_refilter", "app_list_search_full_rebuild", 0.70),
            ("update_repository_compact_index_decode", "update_repository_catalog_decode", 0.60),
        ):
            if data[candidate]["checksum"] != data[control]["checksum"]:
                raise ValueError(f"unequal workloads for {candidate} and {control}")
            previous = measurement(data, control, "p95_ms")
            if previous <= 0:
                raise ValueError(f"comparison baseline must be positive: {control}.p95_ms")
            ceiling(candidate + "_relative", measurement(data, candidate, "p95_ms"),
                    previous * ratio)
    elif mode == "app":
        for name, (statistic, budget) in APP_BUDGETS.items():
            ceiling(name, measurement(data, name, statistic), budget)
        memory = records(report, "APP_MEMORY")
        deltas = [measurement(memory, name, "delta_bytes", allow_negative=True)
                  for name in memory if re.fullmatch(r"repeated_selection(?:_\d+)?", name)]
        if not deltas:
            raise ValueError("missing repeated_selection memory measurement")
        ceiling("repeated_selection_memory", max(deltas), 24 * 1024 * 1024)
    else:
        control = records(baseline, "APP_BENCHMARK")
        for name, (statistic, ratio) in COMPARISON_LIMITS.items():
            previous = measurement(control, name, statistic)
            if previous <= 0:
                raise ValueError(f"comparison baseline must be positive: {name}.{statistic}")
            ceiling(name + "_ratio", measurement(data, name, statistic) / previous, ratio)
    if mode != "complexity":
        ceiling("runtime_warnings", runtime_warnings(log), 0)
    return not failures


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="mode", required=True)
    commands.add_parser("complexity").add_argument("report", type=Path)
    paired = commands.add_parser("compare-complexity")
    paired.add_argument("--baseline", type=Path, nargs="+", required=True)
    paired.add_argument("--candidate", type=Path, nargs="+", required=True)
    app = commands.add_parser("app")
    app.add_argument("report", type=Path)
    app.add_argument("log", type=Path)
    comparison = commands.add_parser("compare")
    comparison.add_argument("baseline", type=Path)
    comparison.add_argument("report", type=Path)
    comparison.add_argument("log", type=Path, nargs="?")
    comparison.add_argument("--report-only", action="store_true")
    args = parser.parse_args()
    log = getattr(args, "log", None)
    if args.mode == "compare" and log is None:
        log = args.report.with_suffix(".log")
    try:
        if args.mode == "compare-complexity":
            compare_complexity(args.baseline, args.candidate)
            return 0
        passed = check(args.mode, args.report, log=log, baseline=getattr(args, "baseline", None))
    except (OSError, ValueError) as error:
        print(f"{args.mode.upper()} GATE UNVERIFIED: {error}", file=sys.stderr)
        # Report-only permits unmet targets, but malformed evidence is still an error.
        return 2
    return 0 if passed or getattr(args, "report_only", False) else 1


if __name__ == "__main__":
    sys.exit(main())
