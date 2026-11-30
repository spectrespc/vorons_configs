#!/usr/bin/env python3
"""Cold Z0, eddy table and thermal-compensation helpers for ``bringup.sh``.

The ``z-cal`` stage keeps the repository as the source of truth: every value
that Klipper would normally persist with ``SAVE_CONFIG`` is harvested from
``configfile.save_config_pending_items``, written into
``printers/<id>/local/{eddy,thermal}.cfg`` and applied by a Klipper restart.

The live autosave block is parsed after every include, so a stale value there
shadows the repository file.  ``autosave-clear`` removes exactly one option
from one ``#*# [section]`` block (with a backup), which is what makes
``position_endstop`` and the calibration keys take effect from git.

Usage:
  bringup_thermal.py anchor-step --url URL --target-z 0.01
  bringup_thermal.py harvest --section "probe_eddy_current fly_eddy_probe" \\
      --keys calibrate --out /tmp/eddy.json
  bringup_thermal.py patch --file printers/v24-350/local/eddy.cfg \\
      --section "probe_eddy_current fly_eddy_probe" --from-json /tmp/eddy.json \\
      --comment "# captured 2026-11-29 by bringup.sh z-cal"
  bringup_thermal.py autosave-clear --file ~/printer_data/config/printer.cfg \\
      --section stepper_z --option position_endstop --backup
  bringup_thermal.py coeff --samples samples.json
  bringup_thermal.py selftest

Exit status: 0 success, 1 gate/parse failure, 2 usage or transport error,
3 ``anchor-step``: the manual probe is not active yet (caller should wait).
"""

from __future__ import annotations

import argparse
import json
import os
import re
import shutil
import sys
import tempfile
from datetime import date, datetime

try:
    from bringup_api import Moonraker, MoonrakerError
except ImportError:  # imported as scripts/lib/bringup_thermal.py from elsewhere
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
    from bringup_api import Moonraker, MoonrakerError

OPTION_RE = re.compile(r"^([A-Za-z0-9_]+)\s*[:=]")
AUTOSAVE_SECTION_RE = re.compile(r"^#\*#\s*\[([^\]]+)\]\s*$")
PROVENANCE_RE = re.compile(r"^#.*\bbringup\.sh\b.*$")
AUTOSAVE_PREFIX = "#*# "


# --- config file patching --------------------------------------------------


def render_option(key: str, value: str) -> list[str]:
    """Lines of one Klipper option, multi-line values indented with a tab.

    >>> render_option("temp_coeff", "0.00012")
    ['temp_coeff: 0.00012']
    >>> render_option("calibrate", "\\n0.05:1,\\n0.09:2,")
    ['calibrate =', '\\t0.05:1,', '\\t0.09:2,']
    """
    lines = [line.strip() for line in str(value).splitlines() if line.strip()]
    if len(lines) <= 1:
        return ["%s: %s" % (key, lines[0] if lines else "")]
    return ["%s =" % key] + ["\t" + line for line in lines]


def _option_at(line: str) -> str | None:
    if not line or line[0] in " \t" or line.lstrip().startswith("#"):
        return None
    match = OPTION_RE.match(line)
    return match.group(1) if match else None


def _block_end(lines: list[str], start: int) -> int:
    index = start + 1
    while index < len(lines):
        line = lines[index]
        if not line.strip() or line[0] not in " \t":
            break
        index += 1
    return index


def patch_section_text(
    text: str, section: str, values: dict[str, str], comment: str | None = None
) -> tuple[str, bool]:
    """Insert or update options of one section; atomic caller, idempotent.

    >>> text = "[probe]\\ncalibrate =\\n\\t0.1:1,\\n\\t0.2:2,\\nspeed: 10\\n"
    >>> new, changed = patch_section_text(
    ...     text, "probe", {"calibrate": "\\n0.1:3,\\n0.2:4,"}, "# captured by bringup.sh")
    >>> changed, "0.1:3" in new, new.count("[probe]")
    (True, True, 1)
    >>> again, changed_again = patch_section_text(
    ...     new, "probe", {"calibrate": "\\n0.1:3,\\n0.2:4,"}, "# captured by bringup.sh")
    >>> changed_again, again == new
    (False, True)
    >>> new.count("bringup.sh")
    1
    >>> appended, _ = patch_section_text("", "z_thermal_adjust", {"temp_coeff": "0"})
    >>> appended.splitlines()[0]
    '[z_thermal_adjust]'
    """
    header = "[%s]" % section
    lines = text.splitlines()
    start = None
    for index, line in enumerate(lines):
        if line.strip().lower() == header.lower():
            start = index
            break
    wanted = {key.lower(): (key, str(value)) for key, value in values.items()}
    comment_out: list[str] = []
    seen: set[str] = set()
    stamped = False

    if start is None:
        body: list[str] = []
        if comment:
            body.append(comment)
        for key, value in values.items():
            body.extend(render_option(key, value))
        block = [header] + body
        new_text = "\n".join(lines + ([""] if lines and lines[-1].strip() else [])
                             + block) + "\n"
        return new_text, new_text != text

    end = len(lines)
    for index in range(start + 1, len(lines)):
        if lines[index].strip().startswith("["):
            end = index
            break
    body = lines[start + 1:end]
    index = 0
    while index < len(body):
        key = _option_at(body[index])
        if key is not None and key.lower() in wanted:
            _, value = wanted[key.lower()]
            comment_out.extend(render_option(key, value))
            seen.add(key.lower())
            index = _block_end(body, index)
            continue
        if comment and PROVENANCE_RE.match(body[index].strip()):
            if not stamped:
                comment_out.append(comment)
                stamped = True
            index += 1
            continue
        comment_out.append(body[index])
        index += 1

    if comment and not stamped:
        comment_out.insert(0, comment)
    missing = [key for key in values if key.lower() not in seen]
    if missing:
        last_active = None
        for position, line in enumerate(comment_out):
            if line.strip():
                last_active = position
        insert_at = (last_active + 1) if last_active is not None else 0
        block = []
        for key in missing:
            block.extend(render_option(key, values[key]))
        comment_out[insert_at:insert_at] = block

    new_lines = lines[:start + 1] + comment_out + lines[end:]
    new_text = "\n".join(new_lines) + "\n"
    return new_text, new_text != text


# --- live autosave block ---------------------------------------------------


def clear_autosave_text(
    text: str, section: str, option: str
) -> tuple[str, bool]:
    """Remove one option (and its continuation lines) from the autosave block.

    Only the ``#*# [section]`` block that matches ``section`` is touched, and
    only the option that matches ``option``; every other calibration survives.

    >>> text = ("[include x]\\n#*# [stepper_z]\\n#*# position_endstop = -0.62\\n"
    ...         "#*# [probe]\\n#*# calibrate =\\n#*# \\t0.1:1,\\n#*# \\t0.2:2,\\n")
    >>> new, changed = clear_autosave_text(text, "stepper_z", "position_endstop")
    >>> changed, "position_endstop" in new, "0.1:1" in new
    (True, False, True)
    >>> again, changed_again = clear_autosave_text(new, "stepper_z", "position_endstop")
    >>> changed_again, again == new
    (False, True)
    >>> cleared, _ = clear_autosave_text(text, "probe", "calibrate")
    >>> "0.2:2" in cleared
    False
    """
    lines = text.splitlines()
    target = section.strip().lower()
    option_key = option.strip().lower()
    start = None
    for index, line in enumerate(lines):
        match = AUTOSAVE_SECTION_RE.match(line)
        if match and match.group(1).strip().lower() == target:
            start = index + 1
            break
    if start is None:
        return text, False
    end = len(lines)
    for index in range(start, len(lines)):
        if AUTOSAVE_SECTION_RE.match(lines[index]):
            end = index
            break
    index = start
    while index < end:
        rest = lines[index][len(AUTOSAVE_PREFIX):] if lines[index].startswith(
            AUTOSAVE_PREFIX) else ""
        match = OPTION_RE.match(rest.strip())
        if match and match.group(1).lower() == option_key:
            stop = index + 1
            while stop < end and lines[stop].startswith(AUTOSAVE_PREFIX):
                tail = lines[stop][len(AUTOSAVE_PREFIX):]
                if not tail.strip() or OPTION_RE.match(tail.strip()):
                    break
                stop += 1
            del lines[index:stop]
            return "\n".join(lines) + ("\n" if text.endswith("\n") else ""), True
        index += 1
    return text, False


def write_atomic(path: str, text: str) -> None:
    directory = os.path.dirname(os.path.abspath(path))
    os.makedirs(directory, exist_ok=True)
    handle, temporary = tempfile.mkstemp(prefix=".thermal-", dir=directory)
    try:
        with os.fdopen(handle, "w", encoding="utf-8", newline="\n") as fh:
            fh.write(text)
        if os.path.exists(path):
            os.chmod(temporary, os.stat(path).st_mode & 0o777)
        else:
            os.chmod(temporary, 0o644)
        os.replace(temporary, path)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)


# --- pending items and harvesting ------------------------------------------


def pending_items(payload: object) -> dict:
    """``save_config_pending_items`` out of a query result or a bare map.

    >>> pending_items({"result": {"status": {"configfile": {
    ...     "save_config_pending_items": {"probe": {"calibrate": "x"}}}}}})
    {'probe': {'calibrate': 'x'}}
    >>> pending_items({"probe": {"calibrate": "x"}})
    {'probe': {'calibrate': 'x'}}
    >>> pending_items([])
    {}
    """
    if not isinstance(payload, dict):
        return {}
    node: object = payload.get("result", payload)
    if isinstance(node, dict) and "status" in node:
        node = node["status"]
    if not isinstance(node, dict):
        return {}
    configfile = node.get("configfile", node)
    if not isinstance(configfile, dict):
        return {}
    items = configfile.get("save_config_pending_items")
    if isinstance(items, dict):
        return items
    if items is None and configfile and all(
            isinstance(value, dict) for value in configfile.values()):
        return configfile
    return {}


def harvest(items: dict, section: str, keys: list[str]) -> dict[str, str]:
    """Values of ``keys`` from one pending section (case-insensitive fallback).

    >>> harvest({"probe": {"calibrate": "a", "x": "1"}}, "probe", ["calibrate"])
    {'calibrate': 'a'}
    >>> harvest({"probe": {"calibrate": "a"}}, "PROBE", ["calibrate"])
    {'calibrate': 'a'}
    """
    block = items.get(section)
    if block is None:
        for name, value in items.items():
            if str(name).lower() == section.lower():
                block = value
                break
    if not isinstance(block, dict):
        return {}
    wanted = {key.lower(): key for key in keys}
    found: dict[str, str] = {}
    for name, value in block.items():
        if name.lower() in wanted:
            found[wanted[name.lower()]] = "" if value is None else str(value)
    return found


# --- anchor automation and fit --------------------------------------------


def anchor_delta(z_position: float, target_z: float) -> float:
    """TESTZ distance from the current manual-probe position to the anchor.

    >>> anchor_delta(5.0, 0.01)
    -4.99
    >>> round(anchor_delta(0.01, 0.01), 6)
    0.0
    """
    return target_z - z_position


def fit_linear(samples: list[list[float]]) -> dict:
    """Least-squares ``reading = slope * T + intercept`` and the Z coefficient.

    ``temp_coeff`` is the Klipper value: ``adjust = -temp_coeff * dT`` and a
    positive adjust lifts the tool, while a warm gantry reports a larger PROBE
    reading, so ``temp_coeff = -slope``.

    >>> fit = fit_linear([[20.0, 1.0], [30.0, 1.2], [40.0, 1.4]])
    >>> round(fit["slope"], 6), round(fit["temp_coeff"], 5), round(fit["r2"], 6)
    (0.02, -0.02, 1.0)
    >>> fit_linear([[20.0, 1.0]])
    Traceback (most recent call last):
    ...
    ValueError: at least two samples are required
    """
    points = [(float(pair[0]), float(pair[1])) for pair in samples]
    if len(points) < 2:
        raise ValueError("at least two samples are required")
    count = len(points)
    mean_t = sum(t for t, _ in points) / count
    mean_r = sum(r for _, r in points) / count
    sxx = sum((t - mean_t) ** 2 for t, _ in points)
    if sxx <= 0:
        raise ValueError("all temperatures are equal")
    sxy = sum((t - mean_t) * (r - mean_r) for t, r in points)
    slope = sxy / sxx
    intercept = mean_r - slope * mean_t
    ss_res = sum((r - (slope * t + intercept)) ** 2 for t, r in points)
    ss_tot = sum((r - mean_r) ** 2 for _, r in points)
    r2 = 1.0 - (ss_res / ss_tot) if ss_tot > 0 else 0.0
    readings = [r for _, r in points]
    return {
        "n": count,
        "t_min": min(t for t, _ in points),
        "t_max": max(t for t, _ in points),
        "span_mm": max(readings) - min(readings),
        "slope": slope,
        "intercept": intercept,
        "temp_coeff": -slope,
        "r2": r2,
        "rms_mm": (ss_res / count) ** 0.5,
    }


DRIFT_LINE_RE = re.compile(
    r"Probe Values at Temp ([0-9.]+)C, Z ([0-9.]+)mm: Avg Freq = ([0-9.]+)")


def parse_eddy_table(text: str) -> tuple[float, list[tuple[float, float]]]:
    """``calibration_temp`` and the ``(z, frequency)`` rows of ``calibrate``.

    >>> text = ("[probe_eddy_current p]\\ncalibrate =\\n\\t0.05:100,\\n"
    ...         "\\t0.09:90,\\ncalibration_temp: 30.5\\n")
    >>> cal_temp, rows = parse_eddy_table(text)
    >>> cal_temp, rows
    (30.5, [(0.05, 100.0), (0.09, 90.0)])
    """
    match = re.search(r"^calibrate\s*=\s*\n((?:[ \t]+.*\n)+)", text, re.M)
    if not match:
        raise ValueError("no multi-line 'calibrate' table in the config")
    rows = [(float(z), float(freq))
            for z, freq in re.findall(r"([0-9.]+):([0-9.]+)", match.group(1))]
    if len(rows) < 2:
        raise ValueError("the calibrate table needs at least two rows")
    temp = re.search(r"^calibration_temp\s*:\s*([0-9.]+)", text, re.M)
    if not temp:
        raise ValueError("no calibration_temp in the config")
    return float(temp.group(1)), sorted(rows)


def table_freq(table: list[tuple[float, float]], z: float) -> float:
    """Frequency of the cold eddy table at ``z`` (linear, ends extrapolated).

    >>> table = [(0.0, 1000.0), (1.0, 900.0), (2.0, 700.0)]
    >>> table_freq(table, 0.5), table_freq(table, 2.5)
    (950.0, 600.0)
    """
    if z <= table[0][0]:
        (z0, f0), (z1, f1) = table[0], table[1]
    elif z >= table[-1][0]:
        (z0, f0), (z1, f1) = table[-2], table[-1]
    else:
        for index in range(len(table) - 1):
            if table[index][0] <= z <= table[index + 1][0]:
                (z0, f0), (z1, f1) = table[index], table[index + 1]
                break
    return f0 + (f1 - f0) * (z - z0) / (z1 - z0)


def parse_drift_log(text: str, after: str = "Start printer at",
                    all_runs: bool = False
                    ) -> list[tuple[float, float, float]]:
    """``(temperature, z, frequency)`` rows of the run with the most samples.

    The log keeps every Klipper start, and a restart after the calibration
    would otherwise hide the samples behind a later marker.

    >>> log = ("Start printer at x\\nProbe Values at Temp 70.0C, Z 0.5mm: "
    ...        "Avg Freq = 1000.0\\nStart printer at y\\n"
    ...        "Probe Values at Temp 71.0C, Z 0.5mm: Avg Freq = 900.0\\n")
    >>> parse_drift_log(log)
    [(71.0, 0.5, 900.0)]
    """
    if all_runs:
        return [(float(t), float(z), float(f))
                for t, z, f in DRIFT_LINE_RE.findall(text)]
    chunks = text.split(after) if after in text else [text]
    best: list[tuple[float, float, float]] = []
    for chunk in chunks:
        rows = [(float(t), float(z), float(f))
                for t, z, f in DRIFT_LINE_RE.findall(chunk)]
        if len(rows) >= len(best) and rows:
            best = rows
    return best


def fit_drift_anchored(table: list[tuple[float, float]],
                       samples: list[tuple[float, float, float]],
                       cal_temp: float) -> list[tuple[float, float, float]]:
    """Per-height quadratics ``a + b*T + c*T*T`` through the cold anchor.

    Klipper fits a quadratic in the probe temperature per sampled height and
    then corrects ``freq(T)`` to ``freq(calibration_temp)``.  When the samples
    start ~40 C above ``calibration_temp`` (the hotend keeps the coil warm) the
    quadratic extrapolated down to the anchor lands far below the cold eddy
    table, and the resulting offset is a constant error in every reading
    (measured: 1.14 mm at 75 C).  Anchoring the fit exactly at
    ``(cal_temp, table_freq(z))`` removes that offset while keeping the
    least-squares shape of the measured band.

    >>> table = [(0.5, 1000.0), (1.0, 900.0)]
    >>> samples = [(60.0, 0.5, 940.0), (70.0, 0.5, 930.0), (80.0, 0.5, 910.0)]
    >>> polys = fit_drift_anchored(table, samples, 30.0)
    >>> round(polys[0][0] + polys[0][1] * 30 + polys[0][2] * 900, 6)
    1000.0
    """
    heights = sorted({round(z, 4) for _, z, _ in samples})
    if not heights:
        raise ValueError("no drift samples")
    polynomials = []
    for height in heights:
        points = sorted((t, f) for t, z, f in samples if round(z, 4) == height)
        anchor_z = height
        y0 = table_freq(table, anchor_z)
        su2 = suv = sv2 = sudy = svdy = 0.0
        for t, f in points:
            u = t - cal_temp
            v = t * t - cal_temp * cal_temp
            d = f - y0
            su2 += u * u
            suv += u * v
            sv2 += v * v
            sudy += u * d
            svdy += v * d
        det = su2 * sv2 - suv * suv
        if abs(det) < 1e-9:
            raise ValueError("not enough distinct temperatures at z=%.4f" % height)
        b = (sudy * sv2 - svdy * suv) / det
        c = (su2 * svdy - suv * sudy) / det
        a = y0 - b * cal_temp - c * cal_temp * cal_temp
        polynomials.append((a, b, c))
    return polynomials


def drift_monotonic_errors(polynomials: list[tuple[float, float, float]],
                           start_temp: float, end_temp: float
                           ) -> list[str]:
    """Klipper's check: every height stays strictly below the one beneath it.

    >>> drift_monotonic_errors([(100.0, 0.0, 0.0), (90.0, 0.0, 0.0)], 20, 22)
    []
    >>> drift_monotonic_errors([(90.0, 0.0, 0.0), (100.0, 0.0, 0.0)], 20, 21)
    ['z index 1 >= index 0 at 20 C']
    """
    errors = []
    for temp in range(int(start_temp), int(end_temp) + 1):
        values = [a + b * temp + c * temp * temp for a, b, c in polynomials]
        for index in range(1, len(values)):
            if values[index] >= values[index - 1]:
                errors.append("z index %d >= index %d at %d C"
                              % (index, index - 1, temp))
                return errors
    return errors


def drift_section_values(polynomials: list[tuple[float, float, float]],
                         min_temp: float) -> dict[str, str]:
    """Config values for ``patch --from-json`` (Klipper's own text format).

    >>> values = drift_section_values([(1.0, 2.0, 3.0)], 30.0)
    >>> values["drift_calibration"]
    '\\n1.000000, 2.000000, 3.000000'
    >>> values["drift_calibration_min_temp"]
    '30.000000'
    """
    return {
        "drift_calibration": "\n" + "\n".join(
            "%f, %f, %f" % poly for poly in polynomials),
        "drift_calibration_min_temp": "%f" % min_temp,
    }


# --- Moonraker anchor step -------------------------------------------------


def anchor_step(api: Moonraker, target_z: float,
                accept_timeout: float = 15.0) -> int:
    """One TESTZ+ACCEPT step of an active manual probe; 3 means wait.

    ``ACCEPT`` runs the whole follow-up synchronously: for the eddy table the
    101-point capture, for the temperature probe one 9-height sample.  The
    default HTTP timeout is far too short, so the caller passes a calibration
    budget (``accept_timeout``) instead of losing the result to a timeout.
    """
    status = api.query(["manual_probe"]).get("manual_probe", {}) or {}
    if not status.get("is_active"):
        print("manual_probe=inactive")
        return 3
    position = status.get("z_position")
    if position is None:
        print("ERROR: manual_probe is active without z_position", file=sys.stderr)
        return 1
    position = float(position)
    delta = anchor_delta(position, target_z)
    cursor = api.cursor()
    if abs(delta) > 5e-4:
        api.gcode("TESTZ Z=%.4f" % delta, timeout=60.0)
    try:
        api.gcode("ACCEPT", timeout=accept_timeout)
    except MoonrakerError as exc:
        # ACCEPT runs the whole follow-up synchronously (the eddy table take
        # several minutes, one drift sample about a minute).  Moonraker drops
        # a request that is held open that long, but Klipper has already
        # queued the command: the caller waits for the gcode-store marker.
        text = str(exc)
        if not any(token in text for token in
                   ("timed out", "503", "Disconnected")):
            raise
        print("accepted=1 (queue, marker wait follows)")
        return 0
    entries, _ = api.store_since(cursor)
    for item in entries:
        message = str(item.get("message", ""))
        if "Manual probe failed" in message:
            print("ERROR: ACCEPT rejected the position at Z=%.4f: %s"
                  % (position + delta, message.strip()), file=sys.stderr)
            return 1
    print("accepted=1")
    print("z_position=%.4f" % position)
    print("target_z=%.4f" % target_z)
    print("delta=%.4f" % delta)
    return 0


# --- CLI -------------------------------------------------------------------


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description="Холодный Z0, eddy и тепловые компенсации для bringup.sh.",
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog=(
            "Примеры:\n"
            "  bringup_thermal.py anchor-step --url URL --target-z 0.01\n"
            "  bringup_thermal.py harvest --section \"probe_eddy_current "
            "fly_eddy_probe\" --keys calibrate --out /tmp/eddy.json\n"
            "  bringup_thermal.py coeff --samples /tmp/portal.json\n"
        ),
    )
    parser.add_argument("--url", default=os.environ.get("MOONRAKER_URL",
                                                        "http://127.0.0.1:7125"),
                        help="адрес Moonraker для anchor-step")
    parser.add_argument("--timeout", type=float, default=10.0,
                        help="таймаут одного HTTP-запроса, с")
    sub = parser.add_subparsers(dest="command", required=True)

    anchor = sub.add_parser("anchor-step", help="TESTZ+ACCEPT один шаг")
    anchor.add_argument("--target-z", type=float, required=True,
                        help="абсолютная Z якоря, мм")
    anchor.add_argument("--accept-timeout", type=float, default=15.0,
                        help="ожидание HTTP ACCEPT; после таймаута ждём маркер")
    anchor.add_argument("--url", default=argparse.SUPPRESS)
    anchor.add_argument("--timeout", type=float, default=argparse.SUPPRESS)

    take = sub.add_parser("harvest", help="значения из save_config_pending")
    take.add_argument("--section", required=True)
    take.add_argument("--keys", required=True, help="ключи через запятую")
    take.add_argument("--file", help="JSON запроса (по умолчанию stdin)")
    take.add_argument("--out", help="записать JSON, а не печатать")

    patch = sub.add_parser("patch", help="записать значения в cfg профиля")
    patch.add_argument("--file", required=True)
    patch.add_argument("--section", required=True)
    patch.add_argument("--set", action="append", default=[],
                       help="key=value (можно повторять)")
    patch.add_argument("--from-json", help="JSON из harvest")
    patch.add_argument("--comment", help="строка провенанса")
    patch.add_argument("--date", help="дата для {date} в комментарии")
    patch.add_argument("--dry-run", action="store_true")

    auto = sub.add_parser("autosave-clear",
                          help="удалить опцию из блока SAVE_CONFIG")
    auto.add_argument("--file", required=True)
    auto.add_argument("--section", required=True)
    auto.add_argument("--option", action="append", required=True)
    auto.add_argument("--backup", action="store_true")
    auto.add_argument("--dry-run", action="store_true")

    coeff = sub.add_parser("coeff", help="линейный фит (T, reading)")
    anchor = sub.add_parser(
        "drift-anchor",
        help="пересчитать drift_calibration с привязкой к холодной таблице")
    anchor.add_argument("--config", required=True,
                        help="cfg профиля с calibrate и calibration_temp")
    anchor.add_argument("--log", required=True, help="klippy.log стенда")
    anchor.add_argument("--section", required=True,
                        help="секция temperature_probe")
    anchor.add_argument("--window", type=float, default=12.0,
                        help="брать пробы не ниже T_max - WINDOW, °C")
    anchor.add_argument("--min-temp", type=float,
                        help="явный нижний порог проб (перекрывает --window)")
    anchor.add_argument("--max-temp", type=float, default=80.0,
                        help="верх проверки монотонности, °C")
    anchor.add_argument("--out", help="JSON для patch --from-json")
    coeff.add_argument("--samples", required=True, help="JSON: [[T, r], ...]")

    sub.add_parser("selftest", help="офлайн-проверки")
    return parser


def _load_json(path: str | None) -> object:
    if path:
        with open(path, "r", encoding="utf-8") as handle:
            return json.load(handle)
    return json.load(sys.stdin)


def _run_harvest(args: argparse.Namespace) -> int:
    items = pending_items(_load_json(args.file))
    keys = [key.strip() for key in args.keys.split(",") if key.strip()]
    values = harvest(items, args.section, keys)
    missing = [key for key in keys if key not in values]
    if missing:
        print("ERROR: pending items lack %s in [%s]"
              % (", ".join(missing), args.section), file=sys.stderr)
        return 1
    payload = {"section": args.section, "values": values}
    text = json.dumps(payload, ensure_ascii=False, indent=2) + "\n"
    if args.out:
        write_atomic(args.out, text)
    else:
        sys.stdout.write(text)
    return 0


def _patch_values(args: argparse.Namespace) -> dict[str, str]:
    values: dict[str, str] = {}
    if args.from_json:
        payload = _load_json(args.from_json)
        if isinstance(payload, dict) and isinstance(payload.get("values"), dict):
            payload = payload["values"]
        if not isinstance(payload, dict):
            raise ValueError("%s does not hold a value map" % args.from_json)
        values.update({str(key): str(value) for key, value in payload.items()})
    for item in args.set:
        key, separator, value = item.partition("=")
        if not separator or not key.strip():
            raise ValueError("--set needs key=value, got %r" % item)
        values[key.strip()] = value.strip()
    return values


def _run_patch(args: argparse.Namespace) -> int:
    values = _patch_values(args)
    if not values:
        print("ERROR: patch needs --set or --from-json", file=sys.stderr)
        return 2
    stamp = args.date or date.today().isoformat()
    comment = args.comment.replace("{date}", stamp) if args.comment else None
    with open(args.file, "r", encoding="utf-8") as handle:
        text = handle.read()
    new_text, changed = patch_section_text(text, args.section, values, comment)
    if changed and not args.dry_run:
        write_atomic(args.file, new_text)
    print("changed=%d" % int(changed))
    print("file=%s" % args.file)
    return 0


def _run_autosave(args: argparse.Namespace) -> int:
    with open(args.file, "r", encoding="utf-8") as handle:
        original = handle.read()
    text = original
    for option in args.option:
        text, _ = clear_autosave_text(text, args.section, option)
    changed = text != original
    if changed and not args.dry_run:
        if args.backup:
            stamp = datetime.now().strftime("%Y%m%d-%H%M%S")
            backup = "%s.bak-%s" % (args.file, stamp)
            shutil.copy2(args.file, backup)
            print("backup=%s" % backup)
        write_atomic(args.file, text)
    print("changed=%d" % int(changed))
    print("file=%s" % args.file)
    return 0


def _run_drift_anchor(args: argparse.Namespace) -> int:
    with open(args.config, "r", encoding="utf-8") as handle:
        cal_temp, table = parse_eddy_table(handle.read())
    with open(args.log, "r", encoding="utf-8", errors="replace") as handle:
        samples = parse_drift_log(handle.read(),
                                  all_runs=args.min_temp is not None)
    if not samples:
        print("ERROR: no 'Probe Values' samples in %s" % args.log,
              file=sys.stderr)
        return 1
    top = max(t for t, _, _ in samples)
    floor = args.min_temp if args.min_temp is not None else top - args.window
    kept = [row for row in samples if row[0] >= floor]
    if len({round(row[0], 2) for row in kept}) < 3:
        print("ERROR: fewer than three temperatures above %.2f C" % floor,
              file=sys.stderr)
        return 1
    polynomials = fit_drift_anchored(table, kept, cal_temp)
    errors = drift_monotonic_errors(polynomials, cal_temp, args.max_temp)
    if errors:
        print("ERROR: refitted curve is not monotonic: %s" % errors[0],
              file=sys.stderr)
        return 1
    values = drift_section_values(polynomials, cal_temp)
    payload = {"section": args.section, "values": values}
    if args.out:
        write_atomic(args.out, json.dumps(payload, ensure_ascii=False,
                                          indent=2) + "\n")
    else:
        sys.stdout.write(json.dumps(payload, ensure_ascii=False, indent=2) + "\n")
    print("kept=%d of %d samples, T=%.2f..%.2f, anchor=%.3f"
          % (len(kept), len(samples), min(t for t, _, _ in kept), top, cal_temp))
    return 0


def _run_coeff(args: argparse.Namespace) -> int:
    payload = _load_json(args.samples)
    if isinstance(payload, dict):
        payload = payload.get("samples", [])
    if not isinstance(payload, list):
        print("ERROR: samples must be a list of [temperature, reading]",
              file=sys.stderr)
        return 2
    try:
        fit = fit_linear(payload)
    except (TypeError, ValueError) as exc:
        print("ERROR: %s" % exc, file=sys.stderr)
        return 1
    print("n=%d" % fit["n"])
    print("t_min=%.2f" % fit["t_min"])
    print("t_max=%.2f" % fit["t_max"])
    print("span_mm=%.4f" % fit["span_mm"])
    print("slope=%.6f" % fit["slope"])
    print("temp_coeff=%.5f" % fit["temp_coeff"])
    print("r2=%.5f" % fit["r2"])
    print("rms_mm=%.5f" % fit["rms_mm"])
    return 0


def main(argv: list[str] | None = None) -> int:
    args = build_parser().parse_args(sys.argv[1:] if argv is None else argv)
    if args.command == "selftest":
        return selftest()
    if args.command == "harvest":
        return _run_harvest(args)
    if args.command == "patch":
        try:
            return _run_patch(args)
        except (OSError, ValueError) as exc:
            print("ERROR: %s" % exc, file=sys.stderr)
            return 2
    if args.command == "autosave-clear":
        return _run_autosave(args)
    if args.command == "coeff":
        return _run_coeff(args)
    if args.command == "drift-anchor":
        try:
            return _run_drift_anchor(args)
        except (OSError, ValueError) as exc:
            print("ERROR: %s" % exc, file=sys.stderr)
            return 2
    if args.command == "anchor-step":
        api = Moonraker(args.url, args.timeout)
        try:
            return anchor_step(api, args.target_z, args.accept_timeout)
        except MoonrakerError as exc:
            print("ERROR: %s" % exc, file=sys.stderr)
            return 2
    return 2


# --- Offline selftest ------------------------------------------------------


def selftest() -> int:
    import doctest
    import threading
    from http.server import BaseHTTPRequestHandler, HTTPServer

    failures = doctest.testmod(sys.modules[__name__], verbose=False)
    print("doctest: %d failed, %d run" % (failures.failed, failures.attempted))
    bad = failures.failed

    def check(label: str, ok: bool) -> None:
        nonlocal bad
        print("  %-46s %s" % (label, "ok" if ok else "MISMATCH"))
        bad += 0 if ok else 1

    text = (
        "[probe_eddy_current fly_eddy_probe]\n"
        "descend_z: 2.5\n"
        "calibrate =\n"
        "\t0.05:1,\n"
        "\t0.09:2,\n"
        "\n"
        "[temperature_probe fly_eddy_probe]\n"
        "calibration_temp: 28.1\n"
        "calibration_bed_temp: 100\n"
    )
    new, changed = patch_section_text(
        text, "probe_eddy_current fly_eddy_probe",
        {"calibrate": "\n0.05:3,\n0.09:4,"},
        "# captured 2026-11-29 by bringup.sh z-cal",
    )
    again, changed_again = patch_section_text(
        new, "probe_eddy_current fly_eddy_probe",
        {"calibrate": "\n0.05:3,\n0.09:4,"},
        "# captured 2026-11-29 by bringup.sh z-cal",
    )
    cal_temp, table_rows = parse_eddy_table(text)
    drift = [(60.0 + 5 * i, 0.05, 900.0 - 3 * i) for i in range(4)]
    anchored = fit_drift_anchored(table_rows, drift, cal_temp)
    check("drift-anchor: exact at calibration_temp",
          all(abs(a + b * cal_temp + c * cal_temp * cal_temp
                  - table_freq(table_rows, 0.05)) < 1e-6
              for a, b, c in anchored))
    check("drift-anchor: monotonic check passes",
          not drift_monotonic_errors(
              [(100.0 - i, -0.1, 0.0) for i in range(3)], 20.0, 22.0))
    check("patch: multi-line replaced", changed and "0.05:3" in new)
    check("patch: idempotent", not changed_again and again == new)
    check("patch: other section untouched", "calibration_bed_temp: 100" in new)
    check("patch: provenance once", new.count("bringup.sh") == 1)

    new, _ = patch_section_text(
        new, "temperature_probe fly_eddy_probe",
        {"calibration_temp": "29.474196"}, None)
    check("patch: single value updated", "calibration_temp: 29.474196" in new)

    autosave = (
        "[include profile.cfg]\n"
        "#*# [probe_eddy_current fly_eddy_probe]\n"
        "#*# calibrate =\n"
        "#*# \t0.05:1,\n"
        "#*# \t0.09:2,\n"
        "#*#\n"
        "#*# [temperature_probe fly_eddy_probe]\n"
        "#*# calibration_temp = 28.1\n"
        "#*#\n"
        "#*# [stepper_z]\n"
        "#*# position_endstop = -0.62\n"
    )
    cleared, changed = clear_autosave_text(
        autosave, "probe_eddy_current fly_eddy_probe", "calibrate")
    check("autosave: target option removed", changed and "0.05:1" not in cleared)
    check("autosave: other sections kept",
          "calibration_temp = 28.1" in cleared
          and "position_endstop = -0.62" in cleared)
    _, changed_again = clear_autosave_text(
        cleared, "probe_eddy_current fly_eddy_probe", "calibrate")
    check("autosave: idempotent", not changed_again)

    fit = fit_linear([[30.0, 0.01], [40.0, 0.03], [50.0, 0.05]])
    check("coeff: slope and sign",
          abs(fit["slope"] - 0.002) < 1e-9 and abs(fit["temp_coeff"] + 0.002) < 1e-9)
    check("coeff: fit quality", fit["r2"] > 0.999)

    sample = {"result": {"status": {"configfile": {
        "save_config_pending_items": {
            "temperature_probe fly_eddy_probe": {
                "drift_calibration": "\n1,2,3\n4,5,6",
                "drift_calibration_min_temp": "31.5",
            }}}}}}
    found = harvest(pending_items(sample), "temperature_probe fly_eddy_probe",
                    ["drift_calibration", "drift_calibration_min_temp"])
    check("harvest: nested query result",
          found.get("drift_calibration_min_temp") == "31.5")

    state = {"active": False, "z": 5.0, "scripts": [], "accepted": False}

    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def _send(self, payload: dict, status: int = 200) -> None:
            body = json.dumps(payload).encode("utf-8")
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def do_GET(self):
            path = self.path.split("?")[0]
            if path == "/printer/objects/query":
                self._send({"result": {"status": {"manual_probe": {
                    "is_active": state["active"], "z_position": state["z"]}}}})
            elif path == "/server/gcode_store":
                self._send({"result": {"gcode_store": []}})
            else:
                self._send({"error": {"message": "not found"}}, 404)

        def do_POST(self):
            length = int(self.headers.get("Content-Length", 0))
            body = json.loads(self.rfile.read(length) or b"{}")
            script = body.get("script", "")
            state["scripts"].append(script)
            if script.startswith("ACCEPT"):
                state["accepted"] = True
                state["active"] = False
            self._send({"result": "ok"})

    server = HTTPServer(("127.0.0.1", 0), Handler)
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    try:
        api = Moonraker("http://127.0.0.1:%d" % server.server_port, timeout=5)
        check("anchor: inactive returns 3", anchor_step(api, 0.01) == 3)
        state.update(active=True, scripts=[], accepted=False)
        code = anchor_step(api, 0.01)
        check("anchor: active returns 0", code == 0)
        check("anchor: TESTZ and ACCEPT sent",
              state["scripts"] == ["TESTZ Z=-4.9900", "ACCEPT"])
    finally:
        server.shutdown()
        server.server_close()

    print("bringup_thermal selftest: %s" % ("FAILED" if bad else "ok"))
    return 1 if bad else 0


if __name__ == "__main__":
    raise SystemExit(main())