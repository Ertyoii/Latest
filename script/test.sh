#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MODE=
COVERAGE=NO
FILTERS=()
HAS_SELECTION=false
for argument in "$@"; do
  case "$argument" in
    --integration|--ui|--background|--all)
      if [[ -n "$MODE" && "$MODE" != "${argument#--}" ]]; then
        echo "Choose one test mode. Cannot combine --$MODE and $argument." >&2
        exit 2
      fi
      MODE="${argument#--}" ;;
    --coverage) COVERAGE=YES ;;
    -only-testing:*|-skip-testing:*)
      FILTERS+=("$argument")
      [[ "$argument" != -only-testing:* ]] || HAS_SELECTION=true ;;
    --help)
      echo "Usage: $0 [--integration|--background|--ui|--all] [--coverage] [-only-testing:target/class/method]"
      echo "Default: unhosted unit tests. --integration: background app-hosted checks."
      echo "--background: both noninteractive lanes. --ui: foreground window/input checks."
      echo "--all: all three sequentially, including foreground tests."
      exit 0 ;;
    *) echo "Unknown argument: $argument" >&2; exit 2 ;;
  esac
done

case "${MODE:-unit}" in
  background) LANES=(unit integration) ;;
  all) LANES=(unit integration ui) ;;
  *) LANES=("${MODE:-unit}") ;;
esac

# Both hosted plans use the same Xcode target. Resolve classes before launching
# either host so a focused integration test never opts into window activation.
FILTER_LANES=()
ui_classes=
for filter in ${FILTERS[@]+"${FILTERS[@]}"}; do
  selector="${filter#*:}"
  case "$selector" in
    'Latest Unit Tests'|'Latest Unit Tests/'*) lanes=unit ;;
    'Latest Tests') lanes="integration ui" ;;
    'Latest Tests/'*)
      if [[ -z "${ui_classes:-}" ]]; then
        ui_classes="$(/usr/bin/python3 -c '
import json, sys
with open(sys.argv[1]) as plan:
    targets = [t for t in json.load(plan)["testTargets"] if t["target"]["name"] == "Latest Tests"]
if len(targets) != 1 or not targets[0].get("selectedTests"):
    sys.exit("LatestUI must select classes for the Latest Tests target")
print(*targets[0]["selectedTests"], sep="\n")
' "$ROOT_DIR/Tests/LatestUI.xctestplan")"
      fi
      suite="${selector#*/}"
      lanes=integration
      if grep -Fxq -- "${suite%%/*}" <<< "$ui_classes"; then lanes=ui; fi ;;
    *) echo "Unknown test target: ${selector%%/*}" >&2; exit 2 ;;
  esac
  matches=false
  for lane in "${LANES[@]}"; do
    [[ " $lanes " != *" $lane "* ]] || matches=true
  done
  if [[ "$matches" == false ]]; then
    echo "Test '$selector' is outside the ${MODE:-unit} lane." >&2
    exit 2
  fi
  FILTER_LANES+=("$lanes")
done

BUILD_DIR="$ROOT_DIR/build"
DERIVED_DATA="$BUILD_DIR/DerivedData"
MODULE_CACHE="$BUILD_DIR/ModuleCache"
RUN_ID="$(date +%Y%m%d-%H%M%S)-$$"
mkdir -p "$BUILD_DIR" "$MODULE_CACHE"

/usr/bin/python3 -m unittest discover -s "$ROOT_DIR/script/tests"
"$ROOT_DIR/script/check_structure.sh"

run_lane() {
  local lane="$1" scheme='Latest' index
  local arguments=() selections=()
  local result="$BUILD_DIR/Latest-Tests-$lane-$RUN_ID.xcresult"
  export TEST_RUNNER_LATEST_UI_TESTS=0 LATEST_UI_TESTS=0
  case "$lane" in
    unit) scheme='Latest Unit Tests' ;;
    integration) arguments+=(-testPlan LatestIntegration) ;;
    ui)
      arguments+=(-testPlan LatestUI)
      export TEST_RUNNER_LATEST_UI_TESTS=1 LATEST_UI_TESTS=1 ;;
  esac
  for index in "${!FILTERS[@]}"; do
    [[ " ${FILTER_LANES[index]} " == *" $lane "* ]] || continue
    arguments+=("${FILTERS[index]}")
    [[ "${FILTERS[index]}" != -only-testing:* ]] || selections+=("${FILTERS[index]#*:}")
  done
  if [[ "$HAS_SELECTION" == true && "${#selections[@]}" == 0 ]]; then return 0; fi
  [[ "$lane" != ui ]] || echo "UI tests open production windows and may take keyboard focus."
  echo "Running $lane tests (coverage=$COVERAGE)"

  xcodebuild \
    -project "$ROOT_DIR/Latest.xcodeproj" \
    -scheme "$scheme" \
    -configuration Debug \
    -destination 'platform=macOS' \
    -derivedDataPath "$DERIVED_DATA" \
    -resultBundlePath "$result" \
    -disableAutomaticPackageResolution \
    -onlyUsePackageVersionsFromResolvedFile \
    CLANG_MODULE_CACHE_PATH="$MODULE_CACHE" \
    CODE_SIGNING_ALLOWED=NO \
    CODE_SIGNING_REQUIRED=NO \
    CODE_SIGN_IDENTITY="" \
    -enableCodeCoverage "$COVERAGE" \
    -parallel-testing-enabled NO \
    -test-timeouts-enabled YES \
    -default-test-execution-time-allowance 60 \
    -maximum-test-execution-time-allowance 120 \
    ${arguments[@]+"${arguments[@]}"} \
    test

  if ((${#selections[@]})); then
    xcrun xcresulttool get test-results tests --compact --path "$result" |
      /usr/bin/python3 "$ROOT_DIR/script/check_test_selection.py" "${selections[@]}"
  fi
}

for lane in "${LANES[@]}"; do
  run_lane "$lane"
done
