#!/usr/bin/env bash
# eval "$(api ...)" and eval "$fit" populate variables shellcheck cannot see.
# shellcheck disable=SC2154
# bringup.sh: first-run commissioning pipeline for one printer profile.
#
# Stages (fixed order):
#   deploy  deploy the profile and restart Klipper
#   tmc     recompute every TMC driver at the motor nominal (tmc_calc), redeploy
#   motion  find max_velocity/max_accel with TEST_SPEED (tmc_tune), apply
#   z-motion find max_z_velocity/max_z_accel with TEST_SPEED_Z (tmc_tune), apply
#   pid-e   PID_CALIBRATE the extruder at 250 C, patch local/pid.cfg, verify
#   pid-b   PID_CALIBRATE the bed at 120 C, patch local/pid.cfg, verify
#   done    summary and a suggested commit message (committing is manual)
#
# The repository stays the source of truth: every stage writes into
# ~/vorons_configs, deploys, restarts Klipper through Moonraker and re-reads the
# result. Note that Klipper's state is committed by the owner, never by this
# script.
#
# State is kept in ~/printer_data/.bringup/<id>.json so an interrupted run can
# be resumed with --from. Use --dry-run to print the plan without sending a
# single command.
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd -- "$SCRIPT_DIR/.." && pwd)"
LIB="$SCRIPT_DIR/lib"
PYTHON_BIN="${PYTHON:-python3}"
DEST="${DEST:-$HOME/printer_data/config}"
URL="${MOONRAKER_URL:-http://127.0.0.1:7125}"
PROFILE=""
FROM=""
ONLY=""
SKIP=""
YES=0
DRY_RUN=0
STATE_DIR="${BRINGUP_STATE_DIR:-$HOME/printer_data/.bringup}"
HOLD_SECONDS="${BRINGUP_HOLD_SECONDS:-30}"
STAGES=(deploy tmc motion z-motion pid-e pid-b z-cal "done")
DIED=0

usage() {
  cat <<'EOF'
Usage: bringup.sh -p PROFILE [options]

Первичная настройка машины: deploy -> tmc -> motion -> z-motion -> pid-e -> pid-b -> z-cal -> done.
Каждый этап пишет изменения в git-клон ~/vorons_configs, деплоит профиль и
перезапускает Klipper через Moonraker. Коммит и push делает владелец.

  -p, --profile ID   профиль printers/<ID> (обязательно)
      --url URL      Moonraker (по умолчанию http://127.0.0.1:7125)
      --dest DIR     живой каталог Klipper (~/printer_data/config)
      --from STAGE   начать с этапа (deploy|tmc|motion|z-motion|pid-e|pid-b|z-cal|done)
      --only STAGE   выполнить только этот этап
      --skip LIST    пропустить этапы (через запятую, можно повторять)
      --state-dir D  каталог состояния (по умолчанию ~/printer_data/.bringup)
      --yes          не спрашивать подтверждение перед движением
      --dry-run      напечатать план, команды не отправлять
  -h, --help         эта справка

Гейты (без них этап не запускается):
  * git status клона пуст (есть что откатить через git checkout);
  * machine.conf валиден, committed profile.cfg не устарел, deploy --check зелёный;
  * uuids.cfg без REPLACE_WITH_;
  * anchors.cfg без TODO для этапов motion/z-motion (z-cal работает с текущими QGL-якорями);
  * Moonraker: Klipper ready, печать не идёт, нагреватели < 45 C;
  * z-cal: фича eddy/eddy_f, y_frame и local/{eddy,thermal}.cfg на месте.

Откат: git -C ~/vorons_configs checkout . && scripts/deploy_configs.sh -p ID -b,
затем POST /machine/restart (на Moonraker v0.10 — /machine/services/restart).
EOF
}

die() {
  DIED=1
  fail_current_stage
  echo "ERROR: $*" >&2
  exit 1
}
step() { printf '\n=== %s\n' "$*"; }
ok() { printf 'OK: %s\n' "$*"; }
warn() { printf 'WARNING: %s\n' "$*" >&2; }

CURRENT_STAGE=""
fail_current_stage() {
  if [[ "$CURRENT_STAGE" == "z-cal" ]] && (( ! DRY_RUN )); then
    zcal_finally
  fi
  if [[ -n "$CURRENT_STAGE" ]] && (( ! DRY_RUN )); then
    state finish --stage "$CURRENT_STAGE" --status fail >/dev/null 2>&1 || true
  fi
}

on_error() {
  local rc=$?
  (( DIED )) && exit "$rc"
  echo "ERROR: команда завершилась с кодом $rc" >&2
  fail_current_stage
  if (( ! DRY_RUN )); then
    api log-tail 30 2>/dev/null || true
  fi
  exit "$rc"
}
trap on_error ERR

while (($#)); do
  case "$1" in
    -p|--profile) PROFILE="${2:?missing value for $1}"; shift 2 ;;
    --url)         URL="${2:?missing value for $1}"; shift 2 ;;
    --dest)        DEST="${2:?missing value for $1}"; shift 2 ;;
    --from)        FROM="${2:?missing value for $1}"; shift 2 ;;
    --only)        ONLY="${2:?missing value for $1}"; shift 2 ;;
    --skip)        SKIP="${SKIP:+$SKIP,}${2:?missing value for $1}"; shift 2 ;;
    --state-dir)   STATE_DIR="${2:?missing value for $1}"; shift 2 ;;
    --yes)         YES=1; shift ;;
    --dry-run)     DRY_RUN=1; shift ;;
    -h|--help)     usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
done

[[ -n "$PROFILE" ]] || { usage >&2; exit 2; }
PROFILE_DIR="$REPO/printers/$PROFILE"
[[ -d "$PROFILE_DIR" ]] || die "профиль не найден: $PROFILE_DIR"
[[ -f "$PROFILE_DIR/machine.conf" ]] || die "нет machine.conf в $PROFILE_DIR"
STATE_FILE="$STATE_DIR/$PROFILE.json"
API=("$PYTHON_BIN" "$LIB/bringup_api.py" --url "$URL")
STATE=("$PYTHON_BIN" "$LIB/bringup_state.py" --file "$STATE_FILE" --profile "$PROFILE")
TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/bringup.XXXXXX")"
cleanup() { rm -rf -- "$TMP_DIR"; }
trap cleanup EXIT

api() { "${API[@]}" "$@"; }
state() { "${STATE[@]}" "$@"; }

# Read one value of a Moonraker object query: ``query`` prints JSON on stdout,
# ``jget a.b.c`` walks the dotted path.  Used for the z-cal polling loops.
jget() {
  "$PYTHON_BIN" -c '
import json, sys
data = json.load(sys.stdin)
for part in sys.argv[1].split("."):
    if not part:
        continue
    data = data[int(part)] if part.isdigit() else data[part]
if isinstance(data, bool):
    print("true" if data else "false")
else:
    print(data)
' "$1"
}

thermal() { "$PYTHON_BIN" "$LIB/bringup_thermal.py" "$@"; }

stage_index() {
  local wanted=$1 index=0 stage
  for stage in "${STAGES[@]}"; do
    if [[ "$stage" == "$wanted" ]]; then
      echo "$index"
      return 0
    fi
    index=$((index + 1))
  done
  echo 255
}

validate_stage() {
  local name=$1 value=$2
  [[ -n "$value" ]] || return 0
  if [[ "$(stage_index "$value")" -eq 255 ]]; then
    echo "ERROR: неизвестный этап $name=$value" >&2
    exit 2
  fi
}

validate_stage --from "$FROM"
validate_stage --only "$ONLY"
if [[ -n "$SKIP" ]]; then
  IFS=',' read -r -a _skipped <<< "$SKIP"
  for skipped in "${_skipped[@]}"; do
    validate_stage --skip "$skipped"
  done
fi

# ---------------------------------------------------------------- selection

STATE_STAGE=""
if [[ -f "$STATE_FILE" ]]; then
  STATE_STAGE="$(state show | sed -n 's/^stage=//p')"
fi

START_INDEX=0
if [[ -n "$ONLY" ]]; then
  START_INDEX="$(stage_index "$ONLY")"
elif [[ -n "$FROM" ]]; then
  START_INDEX="$(stage_index "$FROM")"
elif [[ -n "$STATE_STAGE" ]] && [[ "$STATE_STAGE" != "done" ]]; then
  START_INDEX=$(( $(stage_index "$STATE_STAGE") + 1 ))
elif [[ "$STATE_STAGE" == "done" ]]; then
  START_INDEX=${#STAGES[@]}
fi

stage_enabled() {
  local stage=$1
  if [[ -n "$ONLY" ]]; then
    [[ "$stage" == "$ONLY" ]]
    return
  fi
  if [[ ",$SKIP," == *",$stage,"* ]]; then
    return 1
  fi
  [[ "$(stage_index "$stage")" -ge "$START_INDEX" ]]
}

# ---------------------------------------------------------------- pre-flight

GATE_FAILURES=()
gate_fail() { GATE_FAILURES+=("$1"); }

release_gates() {
  if ((${#GATE_FAILURES[@]} == 0)); then
    return 0
  fi
  echo "Гейты не пройдены:" >&2
  local item
  for item in "${GATE_FAILURES[@]}"; do
    printf '  - %s\n' "$item" >&2
  done
  if (( DRY_RUN )); then
    warn "dry-run: гейты не блокируют (в реальном прогоне bringup остановился бы)"
    return 0
  fi
  die "pre-flight не пройден: устраните пункты выше"
}

stage_preflight() {
  step "S0 pre-flight ($PROFILE)"
  local dirty rendered uuids
  if [[ -d "$REPO/.git" ]]; then
    dirty="$(git -C "$REPO" status --porcelain)"
    if [[ -n "$dirty" ]]; then
      gate_fail "git status не пуст (нужен чистый клон для отката):"$'\n'"$dirty"
    fi
  else
    gate_fail "нет git-клона: $REPO"
  fi

  rendered="$TMP_DIR/profile.expected"
  if ! "$PYTHON_BIN" "$REPO/scripts/render_profile.py" \
      --machine-dir "$PROFILE_DIR" --output "$rendered" >/dev/null 2>&1; then
    gate_fail "machine.conf не проходит валидацию (render_profile.py)"
  elif ! cmp -s "$rendered" "$PROFILE_DIR/profile.cfg"; then
    gate_fail "profile.cfg устарел: ./scripts/deploy_configs.sh -p $PROFILE --render"
  fi

  if ! "$REPO/scripts/deploy_configs.sh" -p "$PROFILE" --check >/dev/null 2>&1; then
    gate_fail "deploy_configs.sh --check не проходит (staging невалиден)"
  fi

  uuids="$DEST/std.config.local/uuids.cfg"
  if [[ ! -f "$uuids" ]]; then
    gate_fail "нет $uuids (сначала выполните deploy)"
  elif grep -q "REPLACE_WITH_" "$uuids"; then
    gate_fail "$uuids содержит REPLACE_WITH_ (впишите реальные UUID)"
  fi

  if grep -q "TODO" "$PROFILE_DIR/anchors.cfg" 2>/dev/null; then
    if stage_enabled motion || stage_enabled z-motion; then
      gate_fail "anchors.cfg содержит TODO: этапы motion/z-motion запрещены до измерений"
    else
      warn "anchors.cfg содержит TODO (этапы motion/z-motion пропущены, это допустимо)"
    fi
  fi

  if stage_enabled z-cal; then
    local features board
    features="$(sed -n 's/^features=//p' "$PROFILE_DIR/machine.conf" | head -n 1)"
    board="$(sed -n 's/^board=//p' "$PROFILE_DIR/machine.conf" | head -n 1)"
    case ",$features," in
      *,eddy,*|*,eddy_f,*) ;;
      *) gate_fail "z-cal требует фичу eddy или eddy_f в machine.conf" ;;
    esac
    case ",$features," in
      *,y_frame,*) ;;
      *) gate_fail "z-cal требует фичу y_frame (портал должен иметь термистор)" ;;
    esac
    [[ -f "$PROFILE_DIR/local/eddy.cfg" ]] \
      || gate_fail "нет $PROFILE_DIR/local/eddy.cfg (запустите deploy или восстановите файл)"
    [[ -f "$PROFILE_DIR/local/thermal.cfg" ]] \
      || gate_fail "нет $PROFILE_DIR/local/thermal.cfg (запустите deploy или восстановите файл)"
    if [[ -n "$board" ]] && ! grep -q '^\[z_thermal_adjust\]' \
        "$REPO/std.configs/sensors/y-frame/$board.cfg" 2>/dev/null; then
      gate_fail "std.configs/sensors/y-frame/$board.cfg не объявляет [z_thermal_adjust]"
    fi
  fi

  if (( DRY_RUN )); then
    echo "dry-run: Moonraker не опрашивается (Klipper ready/idle/нагреватели <${BRINGUP_MAX_TEMP:-45} C)"
  else
    if ! api preflight --max-temp "${BRINGUP_MAX_TEMP:-45}" \
        > "$TMP_DIR/preflight.txt" 2>"$TMP_DIR/preflight.err"; then
      gate_fail "Moonraker/Klipper: $(tr '\n' ' ' < "$TMP_DIR/preflight.err")"
    else
      sed -n 's/^\(klipper_state\|print_state\|extruder\|heater_bed\)=/\1=/p' \
        "$TMP_DIR/preflight.txt"
    fi
  fi
  release_gates
  return 0
}

restart_klipper() {
  local timeout=${1:-60}
  api restart >/dev/null
  if ! api wait-ready --wait "$timeout" >/dev/null; then
    warn "Klipper не вышел в ready за ${timeout} с; последние строки klippy.log:"
    api log-tail 50 2>/dev/null || true
    return 1
  fi
  ok "Klipper ready"
}

deploy_and_restart() {
  "$REPO/scripts/deploy_configs.sh" -p "$PROFILE" -d "$DEST" -b
  restart_klipper 60
}

# ---------------------------------------------------------------- stages

stage_deploy() {
  step "S1 deploy: $PROFILE"
  if (( DRY_RUN )); then
    echo "plan: deploy_configs.sh -p $PROFILE -d $DEST -b"
    echo "plan: POST /machine/restart (fallback /machine/services/restart), ждать state=ready (60 с)"
    return 0
  fi
  deploy_and_restart
}

stage_tmc() {
  step "S2 tmc: номинальные токи и чоппер всех драйверов"
  if (( DRY_RUN )); then
    echo "plan: bringup_tmc.py plan --profile $PROFILE --repo $REPO --dest $DEST"
    echo "plan: bringup_tmc.py apply -> tmc_calc.py --update-module ... --force"
    echo "plan: deploy_configs.sh -b, restart, wait ready"
    return 0
  fi
  "$PYTHON_BIN" "$LIB/bringup_tmc.py" plan --profile "$PROFILE" \
    --repo "$REPO" --dest "$DEST"
  "$PYTHON_BIN" "$LIB/bringup_tmc.py" apply --profile "$PROFILE" \
    --repo "$REPO" --dest "$DEST" || die "расчёт TMC не применён"
  if git -C "$REPO" diff --quiet -- std.configs; then
    ok "модули TMC уже на номинале, deploy не нужен"
    return 0
  fi
  git -C "$REPO" diff --stat -- std.configs
  deploy_and_restart
  ok "TMC-модули пересчитаны (ток и чоппер) и развёрнуты"
}

stage_motion() {
  step "S3 motion: подбор max_velocity/max_accel"
  local tune_args=(--profile "printers/$PROFILE" --url "$URL" --run --apply
                   --iterations 2)
  if (( YES )); then
    tune_args+=(--yes)
  fi
  if (( DRY_RUN )); then
    printf 'plan: tmc_tune.py %s\n' "${tune_args[*]}"
    return 0
  fi
  if (( ! YES )); then
    if [[ ! -t 0 ]]; then
      die "этап motion требует подтверждения оператора (--yes в неинтерактивном режиме)"
    fi
    echo "ВНИМАНИЕ: принтер будет двигаться на предельных скоростях."
    read -r -p "Оператор у E-stop? Продолжить? [y/N] " answer
    case "$answer" in
      y|Y|yes|Yes|да|Да) ;;
      *) die "оператор не подтвердил этап motion" ;;
    esac
  fi
  if ! "$PYTHON_BIN" "$SCRIPT_DIR/tmc_tune.py" "${tune_args[@]}"; then
    die "motion-этап не завершён (Klipper shutdown или ошибка tmc_tune); PID-этапы не запускаются"
  fi
  return 0
}

stage_z_motion() {
  step "S4 z-motion: подбор max_z_velocity/max_z_accel"
  local model
  local tune_args=(--profile "printers/$PROFILE" --url "$URL" --run
                   --apply --z-test --iterations 2 --dest "$DEST")
  model="$(sed -n 's/^model=//p' "$PROFILE_DIR/machine.conf" | head -n 1)"
  if [[ "$model" == "trident" ]]; then
    warn "trident/z_tilt: перекос ловится по трём Z-моторам слабее, чем на v24; следите за гантри вручную"
  fi
  if (( YES )); then
    tune_args+=(--yes)
  fi
  if (( DRY_RUN )); then
    printf 'plan: tmc_tune.py %s\n' "${tune_args[*]}"
    return 0
  fi
  if (( ! YES )); then
    if [[ ! -t 0 ]]; then
      die "этап z-motion требует подтверждения оператора (--yes в неинтерактивном режиме)"
    fi
    echo "ВНИМАНИЕ: Z-портал будет двигаться на предельных скоростях."
    read -r -p "Оператор у E-stop? Продолжить? [y/N] " answer
    case "$answer" in
      y|Y|yes|Yes|да|Да) ;;
      *) die "оператор не подтвердил этап z-motion" ;;
    esac
  fi
  if ! "$PYTHON_BIN" "$SCRIPT_DIR/tmc_tune.py" "${tune_args[@]}"; then
    die "z-motion-этап не завершён (перекос Z, Klipper shutdown или ошибка tmc_tune)"
  fi
  return 0
}

pid_stage() {
  local heater=$1 target=$2 section=$3 timeout=$4 label=$5
  step "$label: PID_CALIBRATE $heater TARGET=$target"
  local heat_gcode sensor cursor pid_file pid_values changed
  case "$heater" in
    extruder)  heat_gcode="M104 S$target"; sensor="extruder" ;;
    heater_bed) heat_gcode="M140 S$target"; sensor="heater_bed" ;;
    *) die "unknown heater $heater" ;;
  esac
  pid_file="$TMP_DIR/pid-$heater.json"

  if (( DRY_RUN )); then
    echo "plan: PID_CALIBRATE HEATER=$heater TARGET=$target (timeout ${timeout} с)"
    echo "plan: bringup_pid.py parse -> patch printers/$PROFILE/local/pid.cfg"
    echo "plan: deploy -b, restart; затем '$heat_gcode' + TEMPERATURE_WAIT"
    echo "plan: verify-hold ${HOLD_SECONDS} с (±1.5 C), затем M104/M140 S0 и M107"
    return 0
  fi

  # Klipper executes gcode/script synchronously: this POST returns when the
  # calibration is finished, so the HTTP timeout is the calibration budget.
  cursor="$(api cursor)"
  if ! api --timeout "$((timeout + 120))" \
      gcode "PID_CALIBRATE HEATER=$heater TARGET=$target" >/dev/null; then
    warn "PID_CALIBRATE $heater прерван; нагреватель мог остаться включённым!"
    warn "проверьте принтер и при необходимости нажмите аварийный стоп"
    api --timeout 15 gcode "M104 S0" >/dev/null 2>&1 || true
    api --timeout 15 gcode "M140 S0" >/dev/null 2>&1 || true
    die "PID_CALIBRATE $heater не завершился за ${timeout} с"
  fi
  api store --count 1000 > "$pid_file"
  if [[ "$(api info | "$PYTHON_BIN" -c 'import json,sys; print(json.load(sys.stdin)["state"])')" != "ready" ]]; then
    api gcode "M104 S0" >/dev/null 2>&1 || true
    api gcode "M140 S0" >/dev/null 2>&1 || true
    die "Klipper не в состоянии ready после PID_CALIBRATE $heater"
  fi

  pid_values="$("$PYTHON_BIN" "$LIB/bringup_pid.py" parse --since "$cursor" < "$pid_file")" \
    || die "в gcode_store нет строки pid_Kp/pid_Ki/pid_Kd"
  eval "$pid_values"
  ok "PID $heater: Kp=$kp Ki=$ki Kd=$kd"

  changed="$("$PYTHON_BIN" "$LIB/bringup_pid.py" patch \
    --file "$PROFILE_DIR/local/pid.cfg" --section "$section" \
    --kp "$kp" --ki "$ki" --kd "$kd" | sed -n 's/^changed=//p')" \
    || die "не удалось записать $PROFILE_DIR/local/pid.cfg"
  if [[ "$changed" == "1" ]]; then
    git -C "$REPO" diff --stat -- "printers/$PROFILE/local/pid.cfg"
    deploy_and_restart
  else
    ok "pid.cfg уже содержит эти значения, deploy не нужен"
  fi

  step "$label: верификация удержания $target C"
  # Same synchronous barrier: TEMPERATURE_WAIT blocks until the heater is there.
  if ! api --timeout "$((timeout + 120))" gcode "$heat_gcode
TEMPERATURE_WAIT SENSOR=$sensor MINIMUM=$((target - 1))" >/dev/null; then
    api --timeout 15 gcode "M104 S0" >/dev/null 2>&1 || true
    api --timeout 15 gcode "M140 S0" >/dev/null 2>&1 || true
    die "нагрев до $target C не завершился за ${timeout} с"
  fi
  eval "$(api verify-hold --sensor "$sensor" --target "$target" --hold "$HOLD_SECONDS")"
  ok "выборка: samples=$samples min=$min max=$max mean=$mean"
  if (( overshoot_warn )); then
    warn "перелёт $overshoot C > 5 C: возможен перегрев, повторите калибровку"
  fi
  if (( ! within_tolerance )); then
    warn "температура вышла за ±1.5 C: проверьте вентилятор/мощность нагревателя"
  fi
  api gcode "M104 S0" >/dev/null 2>&1 || true
  api gcode "M140 S0" >/dev/null 2>&1 || true
  api gcode "M107" >/dev/null 2>&1 || true
  ok "$label завершён, нагреватели выключены"
}

stage_pid_e() { pid_stage extruder 250 extruder 1500 "S5 pid-e"; }
stage_pid_b() { pid_stage heater_bed 120 heater_bed 2700 "S6 pid-b"; }

# ---------------------------------------------------------------- z-cal
#
# Cold Z0 + eddy table + thermal compensation.  Order is not negotiable: the
# Z endstop datum and the eddy table are cold references, so homing, QGL and
# PROBE_EDDY_CURRENT_CALIBRATE run before any heater is switched on.  The bed
# is then warmed with the exhaust fan on (probe drift only), and finally the
# fan is switched off so the gantry warms into z_thermal_adjust.
#
# Nothing is persisted with SAVE_CONFIG: pending values are harvested, written
# to printers/<id>/local/{eddy,thermal}.cfg, deployed and applied by a restart.
# The live autosave block is parsed last, so the same options are removed from
# it (with a backup) or they would shadow the repository values.

ZCAL_EDDY="${ZCAL_EDDY:-fly_eddy_probe}"
ZCAL_EDDY_SECTION="probe_eddy_current $ZCAL_EDDY"
ZCAL_TEMP_SECTION="temperature_probe $ZCAL_EDDY"
ZCAL_ANCHOR_Z="${ZCAL_ANCHOR_Z:-0.01}"
ZCAL_BED="${ZCAL_BED:-125}"
ZCAL_EXTRUDER="${ZCAL_EXTRUDER:-240}"
# Height at which the extruder heats the eddy coil during the drift
# calibration.  Empty means "reuse extruder_heating_z from local/eddy.cfg",
# falling back to 50: a machine that already carries a measured value must not
# be rewritten with a hard-coded default on the next run.  50 C was the
# original value and left the probe at ~64 C on this family of printers, while
# the probe sits at 74-78 C when printing with the bed at 125 C; v24-350
# therefore stores 10.
ZCAL_HEATING_Z="${ZCAL_HEATING_Z:-}"
# Hard ceiling for the drift-calibration target.  The probe saturates around
# 74-78 C next to a 125 C bed and max_validation_temp is 80, so a T_max above
# 80 C (a hotter chamber) must not push TARGET past the usable range.
ZCAL_TARGET_CAP="${ZCAL_TARGET_CAP:-78}"
ZCAL_SAMPLE_STEP="${ZCAL_SAMPLE_STEP:-1.5}"
ZCAL_SAMPLE_COUNT="${ZCAL_SAMPLE_COUNT:-12}"
# The portal asymptote is reached slowly (0.15 C/min early, then slower), so a
# single 1.5 C step can take well over 15 minutes on a cold machine.
ZCAL_SAMPLE_TIMEOUT="${ZCAL_SAMPLE_TIMEOUT:-2400}"
ZCAL_VERIFY_DELTA="${ZCAL_VERIFY_DELTA:-8}"
ZCAL_REPORT="${ZCAL_REPORT:-$STATE_DIR/$PROFILE.z-cal.log}"
ZCAL_ACTIVE=0
ZCAL_COEFF_WRITTEN=0

zcal_note() {
  printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" | tee -a "$ZCAL_REPORT"
}

zcal_finally() {
  (( ZCAL_ACTIVE )) || return 0
  if [[ -n "${ZCAL_HEARTBEAT:-}" ]]; then
    kill "$ZCAL_HEARTBEAT" 2>/dev/null || true
    ZCAL_HEARTBEAT=""
  fi
  api --timeout 20 gcode "TURN_OFF_HEATERS" >/dev/null 2>&1 || true
  api --timeout 15 gcode "M107" >/dev/null 2>&1 || true
  api --timeout 15 gcode "SET_FAN_SPEED FAN=exhaust_fan SPEED=0" >/dev/null 2>&1 || true
  api --timeout 15 gcode "SET_IDLE_TIMEOUT TIMEOUT=1800" >/dev/null 2>&1 || true
  ZCAL_ACTIVE=0
}

zcal_idle() { api --timeout 15 gcode "SET_IDLE_TIMEOUT TIMEOUT=7200" >/dev/null; }

cfg_get() {
  "$PYTHON_BIN" -c '
import re, sys
path, section, option = sys.argv[1:4]
current = None
for line in open(path, encoding="utf-8"):
    stripped = line.strip()
    if stripped.startswith("[") and stripped.endswith("]"):
        current = stripped[1:-1].strip()
    elif current == section and not stripped.startswith("#"):
        match = re.match(r"%s\s*[:=]\s*(\S+)" % re.escape(option), stripped)
        if match:
            print(match.group(1))
            break
' "$1" "$2" "$3"
}

probe_z() {
  api --timeout 120 gcode "PROBE" >/dev/null
  api query probe | jget probe.last_probe_position.2
}

zcal_stat() {
  "$PYTHON_BIN" -c '
import sys
values = [float(value) for value in sys.argv[1:]]
mean = sum(values) / len(values)
print("mean=%.4f" % mean)
print("spread=%.4f" % (max(values) - min(values)))
' "$@"
}

zcal_anchor_step() {
  thermal anchor-step --url "$URL" --target-z "$ZCAL_ANCHOR_Z"
}

zcal_anchor_once() {
  local deadline=$((SECONDS + ${1:-300})) rc
  while (( SECONDS < deadline )); do
    rc=0
    zcal_anchor_step || rc=$?
    case "$rc" in
      0) return 0 ;;
      3) sleep 1 ;;
      *) die "anchor-step: ручной шаг отклонён (код $rc)" ;;
    esac
  done
  die "manual_probe не активировался за ${1:-300} с"
}

zcal_anchor_until_done() {
  local deadline=$((SECONDS + ${1:-7200})) rc active errors=0
  while (( SECONDS < deadline )); do
    rc=0
    zcal_anchor_step || rc=$?
    if (( rc == 0 )); then
      # ACCEPT runs the sample synchronously inside Klipper and the HTTP
      # request is dropped; wait until the helper is gone before asking again.
      local settle=$((SECONDS + 900))
      while (( SECONDS < settle )); do
        active="$(api query manual_probe | jget manual_probe.is_active)"
        [[ "$active" == "false" ]] && break
        sleep 3
      done
      continue
    fi
    if (( rc == 2 )); then
      errors=$((errors + 1))
      if (( errors >= 5 )); then
        die "anchor-step: Moonraker недоступен 5 раз подряд"
      fi
      warn "anchor-step: транспортная ошибка, повтор"
      sleep 5
      continue
    fi
    if (( rc != 3 )); then
      die "anchor-step: ручной шаг отклонён (код $rc)"
    fi
    errors=0
    active="$(api query "$ZCAL_TEMP_SECTION" \
      | jget "$ZCAL_TEMP_SECTION.in_calibration")"
    [[ "$active" == "false" ]] && return 0
    sleep 2
  done
  die "TEMPERATURE_PROBE_CALIBRATE не завершился за ${1:-7200} с"
}

zcal_recover_probe() {
  # A killed run can leave a manual probe or a drift calibration registered;
  # both block the next TEMPERATURE_PROBE_CALIBRATE with "Already ...".
  local active
  active="$(api query manual_probe | jget manual_probe.is_active)"
  if [[ "$active" == "true" ]]; then
    warn "найден незакрытый manual probe: ABORT"
    api --timeout 30 gcode "ABORT" >/dev/null 2>&1 || true
    sleep 2
  fi
  active="$(api query "$ZCAL_TEMP_SECTION" \
    | jget "$ZCAL_TEMP_SECTION.in_calibration")"
  if [[ "$active" == "true" ]]; then
    warn "найдена незавершённая калибровка дрейфа: ABORT"
    api --timeout 30 gcode "ABORT" >/dev/null 2>&1 || true
    sleep 2
  fi
}

zcal_deploy_restart() {
  deploy_and_restart
  zcal_idle
}

zcal_clear_autosave() {
  local section=$1 option
  shift
  [[ -f "$DEST/printer.cfg" ]] \
    || die "нет $DEST/printer.cfg: сначала выполните deploy"
  for option in "$@"; do
    thermal autosave-clear --file "$DEST/printer.cfg" --section "$section" \
      --option "$option" --backup > "$TMP_DIR/autosave.txt" \
      || die "не удалось очистить autosave [$section] $option"
    sed -n 's/^\(changed\|backup\)=/  \1=/p' "$TMP_DIR/autosave.txt"
  done
}

zcal_patch() {
  local file=$1 section=$2 comment=$3
  shift 3
  local args=()
  while (($#)); do
    args+=(--set "$1")
    shift
  done
  thermal patch --file "$file" --section "$section" --comment "$comment" \
    "${args[@]}" | sed -n 's/^\(changed\|file\)=/  \1=/p'
}

zcal_harvest() {
  local section=$1 keys=$2 out=$3
  api query configfile > "$TMP_DIR/configfile.json"
  thermal harvest --file "$TMP_DIR/configfile.json" --section "$section" \
    --keys "$keys" --out "$out" \
    || die "в save_config_pending нет [$section] $keys (калибровка не сохранилась?)"
}

zcal_gate_repeatability() {
  local readings=() i stats
  step "z-cal 0: шлюз повторяемости хома (3 x G28 + PROBE)"
  for i in 1 2 3; do
    api --timeout 900 gcode "G28" >/dev/null
    readings+=("$(probe_z)")
    zcal_note "home_repeat_$i=${readings[-1]}"
  done
  stats="$(zcal_stat "${readings[@]}")"
  eval "$stats"
  ok "хом: mean=$mean spread=$spread (${readings[*]})"
  "$PYTHON_BIN" -c '
import sys
mean, spread = float(sys.argv[1]), float(sys.argv[2])
if spread > 0.05:
    sys.exit("разброс хома %.3f мм > 0.05: датум Z гуляет, калибровка была бы мусором" % spread)
if abs(mean) > 0.05:
    print("WARNING: среднее %.3f мм вне 0.05; шаг 1 скорректирует position_endstop" % mean)
' "$mean" "$spread" || die "шлюз повторяемости хома не пройден"
  zcal_note "home_gate mean=$mean spread=$spread"
}

zcal_measure_datum() {
  api --timeout 900 gcode "G28" >/dev/null
  api --timeout 900 gcode "G28 Z" >/dev/null
  probe_z
}

zcal_fix_datum() {
  local iteration r0 endstop new
  r0="$(zcal_measure_datum)"
  zcal_note "cold_zero_initial=$r0"
  for iteration in 1 2 3; do
    if "$PYTHON_BIN" -c 'import sys; sys.exit(0 if abs(float(sys.argv[1])) <= 0.05 else 1)' "$r0"; then
      ok "Z0: PROBE=$r0 мм, датум в допуске"
      return 0
    fi
    endstop="$(cfg_get "$PROFILE_DIR/printer.cfg" stepper_z position_endstop)"
    new="$("$PYTHON_BIN" -c 'import sys; print("%.4f" % (float(sys.argv[1]) - float(sys.argv[2])))' \
      "${endstop:-0}" "$r0")"
    warn "Z0 итерация $iteration: PROBE=$r0, position_endstop $endstop -> $new"
    zcal_patch "$PROFILE_DIR/printer.cfg" stepper_z \
      "# z-cal cold Z0 $(date -u +%Y-%m-%d): PROBE $r0 -> position_endstop $new by bringup.sh" \
      "position_endstop=$new"
    zcal_clear_autosave stepper_z position_endstop
    zcal_deploy_restart
    r0="$(zcal_measure_datum)"
    zcal_note "cold_zero_iter_$iteration=$r0"
  done
  "$PYTHON_BIN" -c 'import sys; sys.exit(0 if abs(float(sys.argv[1])) <= 0.05 else 1)' "$r0" \
    || die "Z0 не сошёлся: PROBE=$r0 > 0.05 мм после 3 итераций"
  ok "Z0: PROBE=$r0 мм"
}

zcal_cold_zero() {
  local r0
  step "z-cal 1: холодный Z0 (датум концевика, затем QGL и повторный PROBE)"
  # QGL's fine pass refuses a bed surface outside +/-0.5 mm, so the datum is
  # corrected BEFORE the first QGL; the levelling then runs in a valid frame
  # and the final PROBE verifies that QGL did not move the datum.
  zcal_fix_datum
  api --timeout 900 gcode "G28" >/dev/null
  api --timeout 1800 gcode "QUAD_GANTRY_LEVEL" >/dev/null
  api --timeout 900 gcode "G28 Z" >/dev/null
  r0="$(probe_z)"
  zcal_note "after_qgl=$r0"
  if ! "$PYTHON_BIN" -c 'import sys; sys.exit(0 if abs(float(sys.argv[1])) <= 0.05 else 1)' "$r0"; then
    warn "QGL сдвинул датум: PROBE=$r0; повторяю коррекцию position_endstop"
    zcal_fix_datum
    api --timeout 900 gcode "G28" >/dev/null
    api --timeout 1800 gcode "QUAD_GANTRY_LEVEL" >/dev/null
    api --timeout 900 gcode "G28 Z" >/dev/null
    r0="$(probe_z)"
  fi
  "$PYTHON_BIN" -c 'import sys; sys.exit(0 if abs(float(sys.argv[1])) <= 0.05 else 1)' "$r0" \
    || die "Z0 после QGL: PROBE=$r0 > 0.05 мм"
  ok "Z0 после QGL: PROBE=$r0 мм"
}

zcal_eddy_table() {
  local cursor store noise last_z
  step "z-cal 2: таблица eddy на холодном столе"
  api --timeout 900 gcode "G28" >/dev/null
  api --timeout 120 gcode "G1 Z5 F600" >/dev/null
  cursor="$(api cursor)"
  api --timeout 60 gcode "PROBE_EDDY_CURRENT_CALIBRATE CHIP=$ZCAL_EDDY MANUAL_METHOD=manual" >/dev/null
  zcal_anchor_once 300
  api --timeout 900 wait-marker --marker "Total frequency range" --since "$cursor" \
    > "$TMP_DIR/eddy-store.json"
  store="$TMP_DIR/eddy-store.json"
  noise="$(sed -n 's/.*noise \([0-9.]*\)mm.*/\1/p' "$store" | tail -n 1)"
  last_z="$(sed -n 's/.*"z: \([0-9.]*\) #.*/\1/p' "$store" | tail -n 1)"
  [[ -n "$noise" ]] || die "в выводе калибровки нет строки probe_eddy_current: noise"
  "$PYTHON_BIN" -c 'import sys; sys.exit(0 if float(sys.argv[1]) < 0.003 else 1)' "$noise" \
    || die "шум eddy $noise мм >= 0.003: плохой контакт катушки или наводки"
  zcal_note "eddy_noise=$noise last_milestone_z=${last_z:-?}"
  if [[ -n "$last_z" ]]; then
    "$PYTHON_BIN" -c 'import sys; sys.exit(0 if float(sys.argv[1]) >= 2.99 else 1)' "$last_z" \
      || die "калибровка eddy остановилась на z=$last_z (< 3.0): таблица неполная"
  fi
  zcal_harvest "$ZCAL_EDDY_SECTION" calibrate "$TMP_DIR/eddy-table.json"
  zcal_harvest "$ZCAL_TEMP_SECTION" calibration_temp "$TMP_DIR/eddy-temp.json"
  thermal patch --file "$PROFILE_DIR/local/eddy.cfg" --section "$ZCAL_EDDY_SECTION" \
    --from-json "$TMP_DIR/eddy-table.json" \
    --comment "# captured {date} by bringup.sh z-cal: PROBE_EDDY_CURRENT_CALIBRATE, noise ${noise} mm" \
    | sed -n 's/^changed=/  changed=/p'
  thermal patch --file "$PROFILE_DIR/local/eddy.cfg" --section "$ZCAL_TEMP_SECTION" \
    --from-json "$TMP_DIR/eddy-temp.json" \
    --comment "# captured {date} by bringup.sh z-cal: mean probe temperature of the table" \
    | sed -n 's/^changed=/  changed=/p'
  zcal_clear_autosave "$ZCAL_EDDY_SECTION" calibrate
  zcal_clear_autosave "$ZCAL_TEMP_SECTION" calibration_temp
  zcal_deploy_restart
  api --timeout 900 gcode "G28" >/dev/null
  local r
  r="$(probe_z)"
  zcal_note "anchor_check=$r"
  "$PYTHON_BIN" -c 'import sys; sys.exit(0 if abs(float(sys.argv[1])) <= 0.05 else 1)' "$r" \
    || die "проверка якоря после таблицы: PROBE=$r > 0.05 мм"
  ok "eddy: noise=$noise мм, якорь PROBE=$r мм"
}

zcal_thermal_setup() {
  step "z-cal 3a: условия TEMPERATURE_PROBE_CALIBRATE"
  zcal_patch "$PROFILE_DIR/local/eddy.cfg" "$ZCAL_TEMP_SECTION" \
    "# z-cal $(date -u +%Y-%m-%d): drift-calibration conditions (bed ${ZCAL_BED} C, fan on)" \
    "calibration_bed_temp=$ZCAL_BED" \
    "calibration_extruder_temp=$ZCAL_EXTRUDER" \
    "extruder_heating_z=$ZCAL_HEATING_Z" \
    "max_validation_temp=80"
  zcal_clear_autosave "$ZCAL_TEMP_SECTION" calibration_bed_temp \
    calibration_extruder_temp extruder_heating_z max_validation_temp
  zcal_deploy_restart
  local value
  for value in calibration_bed_temp="$ZCAL_BED" calibration_extruder_temp="$ZCAL_EXTRUDER" \
      extruder_heating_z="$ZCAL_HEATING_Z" max_validation_temp=80; do
    ok "eddy.cfg $value"
  done
}

ZCAL_PLATEAU=""

zcal_measure_plateau() {
  local t tmax=-999 i
  step "z-cal 3b: разведка плато датчика (стол ${ZCAL_BED} C, fan on, 10 мин)"
  api --timeout 900 gcode "G28" >/dev/null
  api --timeout 120 gcode "G1 Z$ZCAL_HEATING_Z F600" >/dev/null
  api --timeout 15 gcode "SET_FAN_SPEED FAN=exhaust_fan SPEED=1.0" >/dev/null
  api --timeout 15 gcode "M140 S$ZCAL_BED" >/dev/null
  api --timeout 1800 gcode "TEMPERATURE_WAIT SENSOR=heater_bed MINIMUM=$((ZCAL_BED - 1))" >/dev/null
  api --timeout 15 gcode "M104 S$ZCAL_EXTRUDER" >/dev/null
  api --timeout 1800 gcode "TEMPERATURE_WAIT SENSOR=extruder MINIMUM=$((ZCAL_EXTRUDER - 2))" >/dev/null
  for i in $(seq 1 60); do
    t="$(api query "$ZCAL_TEMP_SECTION" | jget "$ZCAL_TEMP_SECTION.temperature")"
    tmax="$("$PYTHON_BIN" -c 'import sys; print(max(float(sys.argv[1]), float(sys.argv[2])))' "$t" "$tmax")"
    sleep 10
  done
  # With the fan on the coil saturates ~10 C below its printing temperature,
  # and this machine never turns the exhaust fan on for a print (only
  # CANCEL_PRINT touches it).  Measure the real maximum at the sample height
  # with the fan off, otherwise TARGET is capped by the fan and the curve has
  # to be extrapolated exactly where it is used.
  api --timeout 15 gcode "SET_FAN_SPEED FAN=exhaust_fan SPEED=0" >/dev/null
  api --timeout 120 gcode "G1 Z5 F600" >/dev/null
  for i in $(seq 1 60); do
    t="$(api query "$ZCAL_TEMP_SECTION" | jget "$ZCAL_TEMP_SECTION.temperature")"
    tmax="$("$PYTHON_BIN" -c 'import sys; print(max(float(sys.argv[1]), float(sys.argv[2])))' "$t" "$tmax")"
    sleep 10
  done
  ZCAL_PLATEAU="$tmax"
  zcal_note "plateau=$tmax"
}

zcal_eddy_drift() {
  local tmax target current deadline
  zcal_thermal_setup
  zcal_measure_plateau
  tmax="$ZCAL_PLATEAU"
  target="$("$PYTHON_BIN" -c 'import sys; print("%.2f" % min(float(sys.argv[1]) - 3.0, float(sys.argv[2])))' \
    "$tmax" "$ZCAL_TARGET_CAP")"
  # The probe cannot drop below the plateau with the bed still at 125 C: the
  # hot bed keeps it near T_max.  Cool BOTH heaters first (the bed to
  # ZCAL_COOL_BED); the calibration then heats the extruder and switches the
  # bed to calibration_bed_temp after the first sample, which gives the curve
  # its upward span.  STEP shrinks when the remaining span is short, and
  # Klipper needs at least three samples.  The probe follows the bed with a
  # long time constant, so the cool-down budget is 40 minutes.
  api --timeout 15 gcode "M104 S0" >/dev/null
  api --timeout 15 gcode "SET_FAN_SPEED FAN=exhaust_fan SPEED=1.0" >/dev/null
  api --timeout 15 gcode "M140 S${ZCAL_COOL_BED:-60}" >/dev/null
  deadline=$((SECONDS + 2400))
  while (( SECONDS < deadline )); do
    current="$(api query "$ZCAL_TEMP_SECTION" | jget "$ZCAL_TEMP_SECTION.temperature")"
    if "$PYTHON_BIN" -c 'import sys; sys.exit(0 if float(sys.argv[1]) <= float(sys.argv[2]) - 15.0 else 1)' \
        "$current" "$tmax"; then
      break
    fi
    sleep 15
  done
  current="$(api query "$ZCAL_TEMP_SECTION" | jget "$ZCAL_TEMP_SECTION.temperature")"
  local gap step
  gap="$("$PYTHON_BIN" -c 'import sys; print("%.2f" % (float(sys.argv[1]) - float(sys.argv[2])))' \
    "$target" "$current")"
  step="$("$PYTHON_BIN" -c 'import sys
gap = float(sys.argv[1])
print(3 if gap >= 10.5 else 2 if gap >= 6.5 else 1)' "$gap")"
  zcal_note "drift_target=$target start_temp=$current gap=$gap step=$step"
  # The samples run with the fan off so the coil climbs into its printing
  # range; the fan was only used to pull the bed down quickly.
  api --timeout 15 gcode "SET_FAN_SPEED FAN=exhaust_fan SPEED=0" >/dev/null
  "$PYTHON_BIN" -c 'import sys; sys.exit(0 if float(sys.argv[2]) - float(sys.argv[1]) >= 2.5 * float(sys.argv[3]) else 1)' \
    "$current" "$target" "$step" \
    || die "датчик не остыл: TARGET=$target, текущий $current, шаг $step — меньше 3 проб; нужно охладить сильнее"
  api --timeout 1800 gcode "TEMPERATURE_PROBE_CALIBRATE PROBE=$ZCAL_EDDY TARGET=$target STEP=$step MANUAL_METHOD=manual" >/dev/null
  zcal_anchor_until_done 7200
  zcal_harvest "$ZCAL_TEMP_SECTION" drift_calibration,drift_calibration_min_temp \
    "$TMP_DIR/drift.json"
  # Klipper corrects freq(T) to freq(calibration_temp), but the coil cannot
  # start at calibration_temp (the hotend keeps it ~40 C warm), so the
  # quadratic extrapolated down to the cold table misses it: measured 1.14 mm
  # of reading error at 75 C.  Refit with the table as an exact anchor and use
  # that only when it passes the monotonicity check.
  local drift_json="$TMP_DIR/drift.json"
  if thermal drift-anchor --config "$PROFILE_DIR/local/eddy.cfg" \
      --log "$DEST/../logs/klippy.log" --section "$ZCAL_TEMP_SECTION" \
      --window "${ZCAL_DRIFT_WINDOW:-12}" --max-temp 80 \
      --out "$TMP_DIR/drift-anchor.json" >> "$ZCAL_REPORT" 2>&1; then
    drift_json="$TMP_DIR/drift-anchor.json"
    zcal_note "drift_anchor=ok"
  else
    warn "drift-anchor не прошёл проверку: остаётся фит Klipper (возможна ошибка на верхнем краю)"
  fi
  thermal patch --file "$PROFILE_DIR/local/eddy.cfg" --section "$ZCAL_TEMP_SECTION" \
    --from-json "$drift_json" \
    --comment "# captured {date} by bringup.sh z-cal: TEMPERATURE_PROBE_CALIBRATE, bed ${ZCAL_BED} C, target ${target} C, step ${step} C, start ${current} C, fan on" \
    | sed -n 's/^changed=/  changed=/p'
  zcal_clear_autosave "$ZCAL_TEMP_SECTION" drift_calibration drift_calibration_min_temp
  zcal_deploy_restart
  local enabled
  enabled="$(api query "$ZCAL_TEMP_SECTION" | jget "$ZCAL_TEMP_SECTION.compensation_enabled")"
  [[ "$enabled" == "true" ]] || die "компенсация дрейфа eddy не включилась (compensation_enabled=$enabled)"
  api --timeout 15 gcode "SET_FAN_SPEED FAN=exhaust_fan SPEED=1.0" >/dev/null
  api --timeout 15 gcode "M140 S$ZCAL_BED" >/dev/null
  api --timeout 1800 gcode "TEMPERATURE_WAIT SENSOR=heater_bed MINIMUM=$((ZCAL_BED - 1))" >/dev/null
  api --timeout 900 gcode "G28" >/dev/null
  local r
  r="$(probe_z)"
  zcal_note "hot_probe=$r"
  "$PYTHON_BIN" -c 'import sys; sys.exit(0 if abs(float(sys.argv[1])) <= 0.15 else 1)' "$r" \
    || die "горячий стол: PROBE=$r > 0.15 мм при включённой компенсации"
  ok "eddy drift: target=${target} C, compensation_enabled=1, горячий PROBE=$r мм"
}

ZCAL_SAMPLES_FILE=""

zcal_probe_temp() {
  api query "$ZCAL_TEMP_SECTION" | jget "$ZCAL_TEMP_SECTION.temperature"
}

zcal_wait_probe_stable() {
  # The eddy coil needs 10-20 minutes next to a 125 C bed before it settles.
  # Sampling before that puts uncompensated drift into the portal curve, which
  # dominates the 0.001 mm/C signal.  A 5 minute window is the slowest drift
  # that still counts as stable (0.06 C/min).
  local budget=${1:-1800} before after deadline
  deadline=$((SECONDS + budget))
  before="$(zcal_probe_temp)"
  while (( SECONDS < deadline )); do
    sleep 300
    after="$(zcal_probe_temp)"
    if "$PYTHON_BIN" -c 'import sys; sys.exit(0 if abs(float(sys.argv[1]) - float(sys.argv[2])) <= 0.3 else 1)' \
        "$after" "$before"; then
      zcal_note "probe_stable=$after"
      return 0
    fi
    before="$after"
  done
  warn "датчик eddy не стабилизировался за ${budget} с (${after:-?} C)"
  return 1
}

zcal_portal_samples() {
  local samples="[" count=0 last_t="" t r tp deadline
  step "z-cal 4a: стол ${ZCAL_BED} C с fan on, стабилизация eddy, затем портал (fan off) и пробы"
  api --timeout 15 gcode "M104 S0" >/dev/null
  # Heat the bed with the exhaust fan ON: the frame then stays near room
  # temperature while the coil reaches its real operating temperature, so the
  # series starts from the cold asymptote of the portal and can cover the
  # >= 15 C span.  With the fan off from a cold start the coil climbs 8 C
  # during the first samples and that uncompensated drift contaminates them.
  api --timeout 15 gcode "SET_FAN_SPEED FAN=exhaust_fan SPEED=1.0" >/dev/null
  api --timeout 15 gcode "M140 S$ZCAL_BED" >/dev/null
  api --timeout 1800 gcode "TEMPERATURE_WAIT SENSOR=heater_bed MINIMUM=$((ZCAL_BED - 1))" >/dev/null
  api --timeout 900 gcode "G28" >/dev/null
  api --timeout 120 gcode "G1 Z5 F600" >/dev/null
  zcal_wait_probe_stable 2400 || true
  # Fan off: the portal now warms towards its asymptote.  The coil plateaus a
  # few degrees higher without the fan, so wait once more before the first
  # sample and only then capture the reference temperature.
  api --timeout 15 gcode "SET_FAN_SPEED FAN=exhaust_fan SPEED=0" >/dev/null
  zcal_wait_probe_stable 1800 || true
  api --timeout 900 gcode "G28 Z" >/dev/null
  t="$(api query z_thermal_adjust | jget z_thermal_adjust.temperature)"
  last_t="$t"
  tp="$(zcal_probe_temp)"
  r="$(probe_z)"
  samples+="[${t},${r},${tp}]"
  count=1
  zcal_note "portal_sample_1 t=$t reading=$r probe=$tp"
  while (( count < ZCAL_SAMPLE_COUNT )); do
    deadline=$((SECONDS + ZCAL_SAMPLE_TIMEOUT))
    while (( SECONDS < deadline )); do
      t="$(api query z_thermal_adjust | jget z_thermal_adjust.temperature)"
      if "$PYTHON_BIN" -c 'import sys; sys.exit(0 if float(sys.argv[1]) - float(sys.argv[2]) >= float(sys.argv[3]) else 1)' \
          "$t" "$last_t" "$ZCAL_SAMPLE_STEP"; then
        break
      fi
      sleep 15
    done
    if (( SECONDS >= deadline )); then
      warn "портал не нагрелся на ${ZCAL_SAMPLE_STEP} C за ${ZCAL_SAMPLE_TIMEOUT} с; серия остановлена"
      break
    fi
    tp="$(zcal_probe_temp)"
    r="$(probe_z)"
    samples+=",[${t},${r},${tp}]"
    last_t="$t"
    count=$((count + 1))
    zcal_note "portal_sample_$count t=$t reading=$r probe=$tp"
  done
  samples+="]"
  ZCAL_SAMPLES_FILE="$TMP_DIR/portal-samples.json"
  printf '%s\n' "$samples" > "$ZCAL_SAMPLES_FILE"
  zcal_note "portal_samples=$count"
}

zcal_portal() {
  local fit coeff delta_t probe_span n r2 temp_coeff
  zcal_portal_samples
  if [[ ! -s "$ZCAL_SAMPLES_FILE" ]] \
      || ! "$PYTHON_BIN" -c 'import json,sys; sys.exit(0 if len(json.load(open(sys.argv[1]))) >= 2 else 1)' \
          "$ZCAL_SAMPLES_FILE"; then
    warn "меньше двух проб портала: temp_coeff не записан"
    return 0
  fi
  fit="$(thermal coeff --samples "$ZCAL_SAMPLES_FILE")"
  eval "$fit"
  delta_t="$("$PYTHON_BIN" -c 'import sys; print("%.2f" % (float(sys.argv[1]) - float(sys.argv[2])))' \
    "$t_max" "$t_min")"
  # Third field of every sample is the eddy coil temperature: the drift
  # compensation only holds while the coil stays in the calibrated range.
  probe_span="$("$PYTHON_BIN" -c '
import json, sys
data = json.load(open(sys.argv[1]))
temps = [float(point[2]) for point in data if len(point) > 2]
print("%.2f" % (max(temps) - min(temps)) if temps else "0")
' "$ZCAL_SAMPLES_FILE")"
  zcal_note "portal_fit n=$n t=${t_min}..${t_max} span_mm=$span_mm slope=$slope r2=$r2 probe_span=$probe_span"
  # A coefficient from a short or curved series is worse than no coefficient:
  # every gate below must pass, otherwise the neutral 0 stays in place.
  if ! "$PYTHON_BIN" -c '
import sys
n, span, r2, coeff, probe_span = (float(value) for value in sys.argv[1:6])
reasons = []
if n < 8:
    reasons.append("n=%d < 8" % n)
if span < 15.0:
    reasons.append("span=%.2f C < 15" % span)
if r2 < 0.9:
    reasons.append("r2=%.3f < 0.9" % r2)
if not 0.0002 <= abs(coeff) <= 0.003:
    reasons.append("|temp_coeff|=%.5f outside 0.0002..0.003" % abs(coeff))
if probe_span > 2.0:
    reasons.append("probe spread=%.2f C > 2" % probe_span)
if reasons:
    print("; ".join(reasons))
    sys.exit(1)
' "$n" "$delta_t" "$r2" "$temp_coeff" "$probe_span" > "$TMP_DIR/portal-gate.txt"; then
    warn "фит портала не прошёл шлюз ($(cat "$TMP_DIR/portal-gate.txt")): temp_coeff не записан (нейтральный 0)"
    return 0
  fi
  coeff="$("$PYTHON_BIN" -c 'import sys; print("%.5f" % float(sys.argv[1]))' "$temp_coeff")"
  thermal patch --file "$PROFILE_DIR/local/thermal.cfg" --section z_thermal_adjust \
    --set "temp_coeff=$coeff" \
    --set max_z_adjustment=1.5 --set z_adjust_off_above=40 \
    --comment "# fitted {date} by bringup.sh z-cal: n=$n T=${t_min}..${t_max} C, slope=$slope mm/C, r2=$r2, span=$span_mm mm, probe ${probe_span} C" \
    | sed -n 's/^changed=/  changed=/p'
  zcal_deploy_restart
  ZCAL_COEFF_WRITTEN=1
  zcal_note "portal_coeff=$coeff"
  ok "z_thermal_adjust: temp_coeff=$coeff (slope=$slope, r2=$r2, span=$delta_t C)"
}

zcal_wait_portal_delta() {
  # $1 warm|cool, $2 reference temperature, $3 delta, $4 budget.  Prints the
  # direction when the delta was reached and nothing on timeout, so the caller
  # can fall back and still record what happened.
  local direction=$1 ref=$2 delta=$3
  local deadline=$((SECONDS + ${4:-2700})) t
  while (( SECONDS < deadline )); do
    t="$(api query z_thermal_adjust | jget z_thermal_adjust.temperature)"
    if [[ "$direction" == "warm" ]]; then
      if "$PYTHON_BIN" -c 'import sys; sys.exit(0 if float(sys.argv[1]) - float(sys.argv[2]) >= float(sys.argv[3]) else 1)' \
          "$t" "$ref" "$delta"; then
        printf '%s\n' "$direction"
        return 0
      fi
    elif "$PYTHON_BIN" -c 'import sys; sys.exit(0 if float(sys.argv[2]) - float(sys.argv[1]) >= float(sys.argv[3]) else 1)' \
        "$t" "$ref" "$delta"; then
      printf '%s\n' "$direction"
      return 0
    fi
    sleep 15
  done
  return 0
}

zcal_sign_setup() {
  # Bed at printing temperature, fan off, toolhead homed.  The following G28 Z
  # lets [z_thermal_adjust] capture the current sensor value as its reference.
  # Called again after the inversion restart, which switches heaters off.
  api --timeout 15 gcode "SET_FAN_SPEED FAN=exhaust_fan SPEED=0" >/dev/null
  api --timeout 15 gcode "M140 S$ZCAL_BED" >/dev/null
  api --timeout 1800 gcode "TEMPERATURE_WAIT SENSOR=heater_bed MINIMUM=$((ZCAL_BED - 1))" >/dev/null
  api --timeout 900 gcode "G28" >/dev/null
  api --timeout 900 gcode "G28 Z" >/dev/null
}

ZCAL_SIGN_DIRECTION=""
ZCAL_SIGN_TEMP=""

zcal_sign_move() {
  # Move the frame at least ZCAL_VERIFY_DELTA away from $1: warm-up first, then
  # the cooling fallback for a gantry that already sits at its asymptote.
  local t0=$1
  ZCAL_SIGN_DIRECTION="$(zcal_wait_portal_delta warm "$t0" "$ZCAL_VERIFY_DELTA" 2700)"
  if [[ -z "$ZCAL_SIGN_DIRECTION" ]]; then
    warn "портал не дал +$ZCAL_VERIFY_DELTA C: охлаждаю вентилятором"
    api --timeout 15 gcode "SET_FAN_SPEED FAN=exhaust_fan SPEED=1.0" >/dev/null
    ZCAL_SIGN_DIRECTION="$(zcal_wait_portal_delta cool "$t0" "$ZCAL_VERIFY_DELTA" 5400)"
  fi
  ZCAL_SIGN_TEMP="$(api query z_thermal_adjust | jget z_thermal_adjust.temperature)"
}

stage_z_cal() {
  step "S7 z-cal: холодный Z0, таблица eddy, тепловые компенсации"
  # ZCAL_HEATING_Z may come from the environment; otherwise reuse the value the
  # machine already carries, so a re-run never reverts a measured height.
  if [[ -z "$ZCAL_HEATING_Z" ]]; then
    ZCAL_HEATING_Z="$(cfg_get "$PROFILE_DIR/local/eddy.cfg" "$ZCAL_TEMP_SECTION" \
      extruder_heating_z 2>/dev/null || true)"
    ZCAL_HEATING_Z="${ZCAL_HEATING_Z:-50}"
  fi
  if (( DRY_RUN )); then
    cat <<EOF
plan: SET_IDLE_TIMEOUT 7200; оператор подтверждает: филамент выгружен, стол холодный, сопло чистое
plan: шлюз 3 x (G28 + PROBE), разброс <= 0.05 мм
plan: G28 -> G28 Z -> PROBE; position_endstop -= r0 до |r0| <= 0.05 (<=3 итерации, до QGL)
plan: затем QUAD_GANTRY_LEVEL (fine pass в окне ±0.5) -> G28 Z -> PROBE
plan: PROBE_EDDY_CURRENT_CALIBRATE CHIP=$ZCAL_EDDY MANUAL_METHOD=manual; anchor-step -> ACCEPT на Z=$ZCAL_ANCHOR_Z
plan: harvest calibrate + calibration_temp -> printers/$PROFILE/local/eddy.cfg, autosave-clear, deploy, G28 + PROBE
plan: calibration_bed_temp=$ZCAL_BED, calibration_extruder_temp=$ZCAL_EXTRUDER, heating_z=$ZCAL_HEATING_Z, max_validation_temp=80
plan: plateau 10 мин (fan on), TEMPERATURE_PROBE_CALIBRATE TARGET=min(T_max-3,$ZCAL_TARGET_CAP) STEP=3/2/1, anchor loop
plan: harvest drift_calibration + min_temp -> local/eddy.cfg, autosave-clear, deploy, hot PROBE <= 0.15 мм
plan: fan on до плато eddy, fan off, ждать стабилизации датчика, стол $ZCAL_BED: $ZCAL_SAMPLE_COUNT проб (шаг $ZCAL_SAMPLE_STEP C) -> coeff -> Local status, гейты n>=8, размах>=15 C, r2>=0.9, |coeff|<=0.003, разброс датчика<=2 C
plan: проверка знака: +$ZCAL_VERIFY_DELTA C портала, PROBE в +/-0.10 мм; на асимптоте — охлаждение fan 1.0; одна инверсия и повтор, иначе temp_coeff=0
EOF
    return 0
  fi
  if (( ! YES )); then
    if [[ ! -t 0 ]]; then
      die "этап z-cal требует подтверждения оператора (--yes в неинтерактивном режиме)"
    fi
    echo "ВНИМАНИЕ: стол будет нагрет до $ZCAL_BED C, хотэнд до $ZCAL_EXTRUDER C."
    echo "Филамент выгружен, сопло чистое, стол холодный? Оператор у E-stop?"
    read -r -p "Продолжить? [y/N] " answer
    case "$answer" in
      y|Y|yes|Yes|да|Да) ;;
      *) die "оператор не подтвердил этап z-cal" ;;
    esac
  fi
  ZCAL_ACTIVE=1
  mkdir -p -- "$STATE_DIR"
  # The stage can idle for tens of minutes inside one synchronous G-code call
  # (QGL, a drift sample).  The heartbeat keeps a supervising SSH session alive
  # and makes an abrupt death visible in the log.
  ( while :; do sleep 30; printf 'z-cal heartbeat %s\n' "$(date -u +%H:%M:%S)"; done ) &
  ZCAL_HEARTBEAT=$!
  trap 'zcal_finally; exit 129' HUP
  trap 'zcal_finally; exit 143' TERM
  trap 'zcal_finally; exit 130' INT
  zcal_note "z-cal start profile=$PROFILE repo=$(git -C "$REPO" rev-parse --short HEAD)"
  api --timeout 15 gcode "SET_IDLE_TIMEOUT TIMEOUT=7200" >/dev/null
  api --timeout 15 gcode "M104 S0" >/dev/null
  api --timeout 15 gcode "M140 S0" >/dev/null
  api --timeout 15 gcode "M107" >/dev/null
  api --timeout 15 gcode "SET_FAN_SPEED FAN=exhaust_fan SPEED=0" >/dev/null
  zcal_recover_probe
  zcal_gate_repeatability
  [[ "${ZCAL_SKIP_COLD:-0}" == "1" ]] || zcal_cold_zero
  [[ "${ZCAL_SKIP_TABLE:-0}" == "1" ]] || zcal_eddy_table
  [[ "${ZCAL_SKIP_DRIFT:-0}" == "1" ]] || zcal_eddy_drift
  [[ "${ZCAL_SKIP_PORTAL:-0}" == "1" ]] || zcal_portal
  # Closed-loop sign check: after the restart the module holds the current
  # temperature as reference, so a further warm-up must not move the probe.
  if (( ! ZCAL_COEFF_WRITTEN )); then
    warn "temp_coeff не записан (малый размах): проверка знака пропущена"
    zcal_finally
    ok "z-cal завершён без коэффициента портала; отчёт: $ZCAL_REPORT"
    return 0
  fi
  step "z-cal 4b: проверка знака (портал +$ZCAL_VERIFY_DELTA C, иначе охлаждение)"
  local t0 r0 t1 r1 delta_t direction
  zcal_sign_setup
  t0="$(api query z_thermal_adjust | jget z_thermal_adjust.temperature)"
  r0="$(probe_z)"
  # After a long calibration the gantry already sits at its asymptote, so the
  # +8 C warm-up may never happen.  The fallback cools the frame with the
  # exhaust fan while the bed stays at printing temperature: the module must
  # compensate both directions.
  zcal_sign_move "$t0"
  t1="$ZCAL_SIGN_TEMP"
  direction="$ZCAL_SIGN_DIRECTION"
  r1="$(probe_z)"
  delta_t="$("$PYTHON_BIN" -c 'import sys; print("%.2f" % abs(float(sys.argv[1]) - float(sys.argv[2])))' \
    "$t1" "$t0")"
  zcal_note "sign_check direction=${direction:-none} t0=$t0 r0=$r0 t1=$t1 r1=$r1"
  if [[ -z "$direction" ]]; then
    warn "портал не сдвинулся на $ZCAL_VERIFY_DELTA C (${delta_t} C): проверку знака повторить вручную"
  elif ! "$PYTHON_BIN" -c 'import sys; sys.exit(0 if abs(float(sys.argv[1]) - float(sys.argv[2])) <= 0.10 else 1)' \
      "$r1" "$r0"; then
    # Compensation is supposed to keep the probe flat; a drift of the full
    # signal means the sign.  Invert once, restart and repeat the whole check.
    local coeff inverted
    coeff="$(cfg_get "$PROFILE_DIR/local/thermal.cfg" z_thermal_adjust temp_coeff)"
    inverted="$("$PYTHON_BIN" -c 'import sys; print("%.5f" % (-float(sys.argv[1])))' "$coeff")"
    warn "PROBE ушёл с $r0 до $r1 мм за $delta_t C ($direction): инвертирую temp_coeff $coeff -> $inverted"
    zcal_patch "$PROFILE_DIR/local/thermal.cfg" z_thermal_adjust \
      "# z-cal sign flip $(date -u +%Y-%m-%d): PROBE $r0 -> $r1 at $delta_t C ($direction), temp_coeff inverted by bringup.sh" \
      "temp_coeff=$inverted"
    zcal_deploy_restart
    ZCAL_COEFF_WRITTEN=0
    zcal_note "sign_check FAILED r0=$r0 r1=$r1; coeff inverted to $inverted"
    zcal_sign_setup
    t0="$(api query z_thermal_adjust | jget z_thermal_adjust.temperature)"
    r0="$(probe_z)"
    zcal_sign_move "$t0"
    t1="$ZCAL_SIGN_TEMP"
    direction="$ZCAL_SIGN_DIRECTION"
    r1="$(probe_z)"
    zcal_note "sign_check retry direction=${direction:-none} t0=$t0 r0=$r0 t1=$t1 r1=$r1"
    if [[ -n "$direction" ]] \
        && "$PYTHON_BIN" -c 'import sys; sys.exit(0 if abs(float(sys.argv[1]) - float(sys.argv[2])) <= 0.10 else 1)' \
          "$r1" "$r0"; then
      ZCAL_COEFF_WRITTEN=1
      ok "знак после инверсии подтверждён ($direction): PROBE $r0 -> $r1 мм"
    else
      # Two failures mean the model is wrong for this machine; a neutral
      # module is better than a wrong one.
      warn "инвертированный коэффициент тоже не держит PROBE ($r0 -> $r1): temp_coeff -> 0"
      zcal_patch "$PROFILE_DIR/local/thermal.cfg" z_thermal_adjust \
        "# z-cal $(date -u +%Y-%m-%d): sign check failed twice (PROBE $r0 -> $r1), temp_coeff reset to 0 by bringup.sh" \
        "temp_coeff=0"
      zcal_deploy_restart
    fi
  else
    ok "знак подтверждён ($direction): PROBE $r0 -> $r1 мм при ${delta_t} C портала"
  fi
  zcal_finally
  ok "z-cal завершён; отчёт: $ZCAL_REPORT"
}

stage_done() {
  step "S8 finalize: сводка для коммита"
  local vm_xy vm_ze velocity accel pid_list status zcal
  vm_xy="$(sed -n 's/^vm_xy=//p' "$PROFILE_DIR/machine.conf" | head -n 1)"
  vm_ze="$(sed -n 's/^vm_ze=//p' "$PROFILE_DIR/machine.conf" | head -n 1)"
  pid_list=""
  for status in pid_e pid_b; do
    if [[ "$(state show | sed -n "s/^status_${status}=//p")" == "ok" ]]; then
      case "$status" in
        pid_e) pid_list="${pid_list}e " ;;
        pid_b) pid_list="${pid_list}bed " ;;
      esac
    fi
  done
  pid_list="${pid_list:-—}"
  zcal="—"
  if [[ "$(state show | sed -n 's/^status_z_cal=//p')" == "ok" ]]; then
    zcal="on"
  fi
  velocity="—"
  accel="—"
  if (( ! DRY_RUN )); then
    eval "$(api query printer | "$PYTHON_BIN" -c '
import json, sys
data = json.load(sys.stdin).get("printer", {})
print("velocity=%s" % data.get("max_velocity", "?"))
print("accel=%s" % data.get("max_accel", "?"))
')"
    git -C "$REPO" diff --stat
  fi
  cat <<EOF

Изменения (проверьте и закоммитьте вручную):
  git -C $REPO status --porcelain
  git -C $REPO diff

Предлагаемое сообщение коммита:
  bringup($PROFILE): tmc@${vm_xy}/${vm_ze}, v/a=${velocity}/${accel}, pid ${pid_list}, z-cal ${zcal}

Деплой уже выполнен; push и тег версии — по команде владельца.
EOF
  return 0
}

# ---------------------------------------------------------------- driver

run_stage() {
  local stage=$1
  CURRENT_STAGE="$stage"
  if (( ! DRY_RUN )); then
    state begin --stage "$stage" \
      --repo-head "$(git -C "$REPO" rev-parse --short HEAD 2>/dev/null || true)" >/dev/null
  fi
  "stage_${stage//-/_}"
  if (( ! DRY_RUN )); then
    state finish --stage "$stage" --status ok >/dev/null
  fi
  CURRENT_STAGE=""
}

printf 'bringup: профиль=%s репозиторий=%s живой каталог=%s\n' \
  "$PROFILE" "$REPO" "$DEST"
if (( DRY_RUN )); then
  echo "DRY-RUN: команды не отправляются, файлы не меняются"
fi
if [[ -n "$STATE_STAGE" ]]; then
  echo "состояние: последний завершённый этап=$STATE_STAGE"
fi

PENDING=0
for stage in "${STAGES[@]}"; do
  if stage_enabled "$stage"; then
    PENDING=$((PENDING + 1))
  fi
done
if (( PENDING == 0 )); then
  ok "нечего выполнять: профиль $PROFILE уже на этапе ${STATE_STAGE:-done}"
  exit 0
fi

stage_preflight

for stage in "${STAGES[@]}"; do
  if ! stage_enabled "$stage"; then
    continue
  fi
  run_stage "$stage"
done

ok "bringup $PROFILE завершён"