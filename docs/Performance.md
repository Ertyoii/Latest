# Release performance

Measured on 12 December 2026 on a 12-core Apple M6 with 32 GiB of memory, macOS 27.2.1 (26B131) and Xcode 27.2 (27B52). The baseline is `c2954b450b550cacbaf361e784c5d0527f6d0604`. Both builds used the same [workloads](../Tests/Performance/ComplexityBenchmarkTest.swift) and their own pinned dependencies.

## What changed

The first provider result can reach the sidebar immediately. Later results still arrive in batches. Search reuses existing rows, and changing one visible app updates its metadata without rebuilding every row. Empty details defer WebKit. The Homebrew index validates its source before decoding, and the notes renderer can select the matching release before processing the rest of a long page.

Each cell gives the median of five run medians in milliseconds, with the lowest and highest run medians in brackets. Each run has 30 samples. The original and revised builds alternated on the same machine without a profiler. All 45 checksums matched in every pair. In 44 of 45 workloads, both the median and p95 fell. The timer-based scheduler rose by 0.068 ms at the median and by 0.031 ms at p95.

| Work per sample | Original, ms | Revised, ms | Change |
| --- | ---: | ---: | ---: |
| Publish 250 discoveries and the first provider result | 157.666 [157.572–158.796] | 0.078 [0.075–0.081] | -99.95% |
| Update the first visible row and lay out 250 apps | 2.755 [2.464–8.591] | 1.581 [1.374–1.623] | -42.61% |
| Filter 1,500 apps through 17 keystrokes | 19.513 [19.284–19.855] | 0.654 [0.646–0.683] | -96.65% |
| Apply those 17 changes with sidebar layout | 53.907 [53.738–54.472] | 15.409 [15.362–15.458] | -71.42% |
| Run 20 multilingual queries on 1,500 apps | 23.083 [23.017–23.230] | 4.997 [4.910–5.042] | -78.35% |
| Scan 250 apps, run five searches and select a row | 14.935 [14.763–14.944] | 5.129 [5.115–5.141] | -65.66% |
| Rescan 250 apps with changed property lists | 22.130 [22.035–22.228] | 7.025 [6.974–7.107] | -68.26% |
| Check 500 apps with immediate provider replies | 3.414 [3.349–3.563] | 0.570 [0.557–0.575] | -83.30% |
| Decode 7,737 synthetic Homebrew records | 71.612 [71.389–71.936] | 5.586 [5.565–5.619] | -92.20% |
| Load the matching compact index from disk | 15.526 [15.478–15.770] | 2.939 [2.922–2.969] | -81.07% |
| Select and render one of 300 HTML releases | 12.834 [12.731–12.890] | 0.417 [0.413–0.430] | -96.75% |
| Prepare 250 styled Markdown bullets | 46.798 [46.550–46.910] | 7.986 [7.910–8.114] | -82.94% |
| Handle 1,024 unmatched brackets and 1,024 blank lines | 44.210 [44.038–44.533] | 0.149 [0.146–0.153] | -99.66% |
| Lay out an empty detail pane | 2.374 [2.192–6.436] | 0.389 [0.360–0.478] | -83.61% |
| Schedule 120 one-millisecond waits with six slots | 40.172 [39.581–40.517] | 40.240 [39.995–40.367] | +0.17% |

These are offline measurements. A provider reply is already available in the first test. The row update and sidebar layout measurements include synchronous layout in an offscreen SwiftUI host. The typing times cover a complete sequence of queries. Actual launch, display presentation, network latency, downloading and installation require separate measurements. The scheduler workload contains at least 20 rounds of timer waits. Small differences there are sensitive to timer coalescing and background activity.

## CPU and memory

Three additional pairs ran the same complete suite. A separate process sampled the Release test host with `ps` roughly every 130 ms from the benchmark header until exit. The table shows median and range. CPU time is the last observed cumulative process time. Memory is the highest observed resident set. Short peaks can fall between samples. The measurements include test fixtures and exclude child processes such as WebKit, so they cannot predict idle app memory.

| Host measurement | Original | Revised | Change |
| --- | ---: | ---: | ---: |
| CPU time in seconds | 21.33 [21.22–21.35] | 5.30 [5.29–5.31] | -75.15% |
| Peak sampled resident memory in MiB | 499.0 [498.1–500.7] | 278.2 [277.9–279.3] | -44.25% |

## Additional checks

- An optimized Swift harness decoded a saved [Homebrew catalog](https://formulae.brew.sh/api/cask.json) with both versions of the production entry decoder. All 7,909 compact records matched, including 5,081 records with app names. In five alternating pairs of launches, each with one warm-up and 11 measured decodes, median wall time fell from 172.7 ms [172.2–173.5] to 24.6 ms [24.4–24.9]. Median CPU time fell from 167.2 to 130.5 ms. Median peak resident memory fell from 90.9 to 41.5 MiB. The catalog was 19,829,520 bytes with SHA-256 `d220a550a43d43dc5dac22ac409cf0781fa875fa3d14d638c0d08278fb56da7d`.
- In a separate reader benchmark, a 96 MiB synthetic Delta executable had a version and commit near the end. Across five alternating pairs of launches with nine reads each, the median read fell from 37.74 ms [37.61–37.99] to 14.37 ms [14.30–14.58]. Median peak resident memory measured by `getrusage` fell from 102.3 to 6.8 MiB.
- A watcher probe created 40 files about a millisecond apart. Before write batching, each of three trials requested 40 scans after the initial walk. With batching, each trial requested one. The watcher spends the first quarter-second of the existing half-second settling period batching filesystem writes. Manual refreshes and post-install reads can start immediately.

## Why six catalog workers

The decoder gives each worker a series of small slices, keeping whole casks together. This limits the extra memory each JSON decoder needs at once. The app targets 128 KiB per slice and uses up to six workers. In Low Power Mode or under serious thermal pressure it processes the same slices serially.

A separate experiment varied worker count on the same saved catalog. Each row shows medians from six fresh processes using 128 KiB slices. The input was already in memory. Each process decoded the catalog once and counted the resulting names and identifiers. Peak resident memory includes the input, decoded entries and Swift runtime.

| Workers | Elapsed, ms | CPU, ms | Peak resident memory, MiB |
| ---: | ---: | ---: | ---: |
| 1 | 90.50 | 89.93 | 34.6 |
| 2 | 59.46 | 115.39 | 35.0 |
| 3 | 49.47 | 137.19 | 35.4 |
| 4 | 40.63 | 149.93 | 36.7 |
| 5 | 32.83 | 146.37 | 36.9 |
| 6 | 27.47 | 144.22 | 38.4 |
| 7 | 27.28 | 158.67 | 39.7 |
| 8 | 26.91 | 172.30 | 39.9 |
| 10 | 23.84 | 188.32 | 41.0 |
| 12 | 22.43 | 198.10 | 41.9 |

Raising the worker cap from six to twelve saved another 5.0 ms at the cost of 37% more CPU time. Keeping six workers leaves capacity for the sidebar and other providers while the catalog loads. These measurements describe the tested machine. Different processors, power states and catalog layouts can shift the tradeoff.

## Repeating the comparison

Run `./script/benchmark_complexity.sh` for one offline Release report. Keep the original and revised builds in separate directories with separate build products. Use identical fixture code in both directories. For the baseline above, export the original source and adapt the two changed APIs in the fixture.

```bash
mkdir -p build
reference=$(mktemp -d "$PWD/build/reference.XXXXXX")
git archive c2954b450b550cacbaf361e784c5d0527f6d0604 | tar -x -C "$reference"
fixture=Tests/Performance/ComplexityBenchmarkTest.swift
sed -e 's/prepare(mixedMarkup).string.count/prepare(mixedMarkup).characters.count/' \
    -e 's/UpdateRepository.decodeCatalog(repositoryCatalogData)/JSONDecoder().decode([UpdateRepository.Entry].self, from: repositoryCatalogData)/' \
    "$fixture" > "$reference/$fixture"
```

Run the following in the same shell. Resolve each build's pinned dependencies once before timing. Save each report before starting another run in that directory.

```bash
for root in "$reference" "$PWD"
do
  (cd "$root" && xcodebuild -resolvePackageDependencies \
    -project Latest.xcodeproj -scheme Latest -derivedDataPath build/DerivedData \
    -onlyUsePackageVersionsFromResolvedFile) || break
done
for i in 1 2 3 4 5
do
  (cd "$reference" && ./script/benchmark_complexity.sh) || break
  cp "$reference/build/complexity-benchmark.txt" "$reference/before-$i.txt"
  ./script/benchmark_complexity.sh || break
  cp build/complexity-benchmark.txt "$reference/after-$i.txt"
done
/usr/bin/python3 script/check_benchmarks.py compare-complexity \
  --baseline "$reference"/before-{1..5}.txt \
  --candidate "$reference"/after-{1..5}.txt
```

The [validation script](../script/check_benchmarks.py) checks the Release header, iteration counts, expected work, timing statistics and comparability of the reports. The regular benchmark also applies absolute and relative p95 limits.

<details>
<summary>All 45 workloads, including tail latency</summary>

Each number is the median of the indicated per-run statistic across five runs, in milliseconds. Each row uses the name printed by the benchmark.

| Fixture | Original p95 | Revised p95 | Original median | Revised median |
| --- | ---: | ---: | ---: | ---: |
| `app_data_store_first_result` | 161.120 | 0.099 | 157.666 | 0.078 |
| `app_data_store_update_batch` | 1.357 | 0.595 | 1.286 | 0.565 |
| `app_list_checking_snapshot` | 1.148 | 0.457 | 0.940 | 0.434 |
| `app_list_incremental_offscreen` | 7.550 | 5.098 | 2.755 | 1.581 |
| `app_list_search_full_rebuild` | 58.443 | 12.083 | 57.081 | 11.785 |
| `app_list_search_multilingual` | 23.517 | 5.092 | 23.083 | 4.997 |
| `app_list_search_offscreen` | 54.758 | 16.188 | 53.907 | 15.409 |
| `app_list_search_refilter` | 35.358 | 1.155 | 34.749 | 1.111 |
| `app_list_search_typing` | 19.938 | 0.676 | 19.513 | 0.654 |
| `app_list_snapshot_build_and_lookup` | 4.620 | 0.558 | 1.942 | 0.535 |
| `bundle_collection_changed_metadata` | 22.743 | 7.549 | 22.130 | 7.025 |
| `bundle_collection_path_filtering` | 12.572 | 4.804 | 12.436 | 4.756 |
| `inventory_preview_to_snapshot` | 2.404 | 1.423 | 2.305 | 1.365 |
| `release_notes_article_selection` | 8.470 | 0.246 | 8.321 | 0.192 |
| `release_notes_empty_offscreen` | 6.899 | 0.884 | 2.374 | 0.389 |
| `release_notes_entity_decode` | 6.891 | 0.434 | 6.633 | 0.405 |
| `release_notes_irregular_markdown` | 45.042 | 0.156 | 44.210 | 0.149 |
| `release_notes_link_selection` | 5.619 | 0.059 | 5.456 | 0.050 |
| `release_notes_markup_parse_and_render` | 13.065 | 0.480 | 12.834 | 0.417 |
| `release_notes_mixed_code_50` | 4.410 | 0.601 | 4.224 | 0.578 |
| `release_notes_mixed_code_500` | 48.435 | 6.019 | 47.758 | 5.882 |
| `release_notes_persistent_cache_eviction` | 5.567 | 2.535 | 5.080 | 1.873 |
| `release_notes_persistent_cache_read` | 4.936 | 3.065 | 4.667 | 2.708 |
| `release_notes_persistent_cache_write` | 4.644 | 2.369 | 4.196 | 1.838 |
| `release_notes_plain_text` | 5.029 | 0.262 | 4.941 | 0.247 |
| `release_notes_prepare_bullets_250` | 48.076 | 8.222 | 46.798 | 7.986 |
| `release_notes_prepare_plain_250` | 36.797 | 3.726 | 36.402 | 3.643 |
| `release_notes_stream_512k` | 2.812 | 0.254 | 2.690 | 0.164 |
| `release_notes_web_document` | 0.952 | 0.208 | 0.929 | 0.190 |
| `scan_search_and_select` | 15.050 | 5.175 | 14.935 | 5.129 |
| `update_check_cached_batch` | 0.420 | 0.067 | 0.396 | 0.063 |
| `update_check_local_scan` | 3.532 | 0.597 | 3.414 | 0.570 |
| `update_check_scheduler_fixture` | 41.375 | 41.406 | 40.172 | 40.240 |
| `update_progress_burst` | 0.616 | 0.364 | 0.507 | 0.299 |
| `update_repository_catalog_decode` | 72.221 | 6.031 | 71.612 | 5.586 |
| `update_repository_changed_catalog_cache_miss` | 14.260 | 0.039 | 13.952 | 0.035 |
| `update_repository_compact_index_decode` | 14.917 | 2.296 | 14.629 | 2.251 |
| `update_repository_entry_metadata_and_matching` | 1.461 | 0.426 | 1.374 | 0.402 |
| `update_repository_lazy_metadata_and_matching` | 1.262 | 0.245 | 1.220 | 0.235 |
| `update_repository_same_size_catalog_cache_miss` | 15.067 | 0.806 | 14.772 | 0.761 |
| `update_repository_warm_catalog_load` | 15.921 | 3.011 | 15.526 | 2.939 |
| `update_result_acceptance_overlap` | 0.196 | 0.184 | 0.170 | 0.151 |
| `version_comparison_repeated_parse` | 0.427 | 0.312 | 0.372 | 0.270 |
| `version_metadata_parse` | 9.552 | 0.189 | 9.304 | 0.175 |
| `version_vendor_metadata_parse` | 7.184 | 0.494 | 7.074 | 0.468 |

</details>
