"""Export Mi Fitness swim workouts into the standard swim-workout JSON schema.

Usage:
    # 单日
    export_swim.py 2026-11-04 [--distance 1025] [--json out.json] [--validate]
    # 日期范围（含首尾两天）
    export_swim.py 2026-11-01 2026-11-30 [--validate]

Reads the stored mifit session (~/.mifit/session.json). Swim = proto_type 9.
Only summary fields + minute-level heart rate are mapped today; `segments` stays
empty until the format-9 record file is reverse-engineered.

Output payload: {"workouts": [SwimWorkout, ...], "notes": [...]}
Each SwimWorkout validates against schemas/swim-workout.schema.json (v1.0).
"""
from __future__ import annotations

import argparse
import datetime as dt
import json
import sys
from pathlib import Path
from typing import Any

from mifit.client import MiFit
from mifit.errors import AuthError

SWIM_PROTO = 9
STROKE_LABEL = {1: "breaststroke", 2: "freestyle", 3: "backstroke", 4: "butterfly", 5: "medley"}

# Apple 五档分界（占最大心率百分比）：Z1<60% · Z2 60–70% · Z3 70–80% · Z4 80–90% · Z5 ≥90%
APPLE_RATIOS = [0.60, 0.70, 0.80, 0.90]

HERE = Path(__file__).resolve().parent
PROJECT_ROOT = HERE.parent
SCHEMA_PATH = PROJECT_ROOT / "schemas" / "swim-workout.schema.json"
DEFAULT_OUT_DIR = PROJECT_ROOT / "exports"


def iso(epoch_s: int, offset_s: int) -> str:
    tz = dt.timezone(dt.timedelta(seconds=offset_s))
    return dt.datetime.fromtimestamp(epoch_s, tz).isoformat(timespec="seconds")


def num(v: Any) -> float | int | None:
    return v if isinstance(v, (int, float)) and not isinstance(v, bool) else None


def estimate_hrmax(age: int, sex: str) -> int:
    """按 Apple 常用年龄公式估算最大心率：男 220-age，女 206-0.88*age。"""
    raw = 220 - age if sex == "male" else 206 - 0.88 * age
    return int(round(raw))


def compute_apple_zones(hr_series: list[dict], hrmax: int | None, source: str) -> dict:
    """按 Apple 五档规则离线归档逐分钟心率；分钟级每点按 60 秒累计。

    hrmax 为 None（无阈值来源）时 available=False，各档置 null。
    注意：这是取数端离线预览；写入端真机以 Apple 系统区间配置为准重算。
    """
    empty = {
        "available": False,
        "source": "none",
        "hrmax_bpm": None,
        "thresholds_bpm": {"z1_ceiling": None, "z2_ceiling": None,
                           "z3_ceiling": None, "z4_ceiling": None},
        "z1_s": None, "z2_s": None, "z3_s": None, "z4_s": None, "z5_s": None,
        "classified_points": 0,
        "note": "未提供最大心率或年龄/性别，无法按 Apple 规则分档；写入端将以 Apple 系统配置为准。",
    }
    if hrmax is None:
        return empty

    buckets = [0, 0, 0, 0, 0]
    classified = 0
    for p in hr_series:
        bpm = p.get("bpm")
        if bpm is None:
            continue
        ratio = bpm / hrmax
        if ratio < APPLE_RATIOS[0]:
            zone = 0
        elif ratio < APPLE_RATIOS[1]:
            zone = 1
        elif ratio < APPLE_RATIOS[2]:
            zone = 2
        elif ratio < APPLE_RATIOS[3]:
            zone = 3
        else:
            zone = 4
        buckets[zone] += 60
        classified += 1

    ceilings = [round(hrmax * r) for r in APPLE_RATIOS]
    return {
        "available": True,
        "source": source,
        "hrmax_bpm": hrmax,
        "thresholds_bpm": {
            "z1_ceiling": ceilings[0],
            "z2_ceiling": ceilings[1],
            "z3_ceiling": ceilings[2],
            "z4_ceiling": ceilings[3],
        },
        "z1_s": buckets[0], "z2_s": buckets[1], "z3_s": buckets[2],
        "z4_s": buckets[3], "z5_s": buckets[4],
        "classified_points": classified,
        "note": "离线预览：分钟级心率按 Apple 最大心率百分比归档；写入端以 Apple 系统区间配置为准。",
    }


def map_workout(raw: dict, hr_points: list[dict], offset_s: int,
                hrmax: int | None, zone_source: str) -> dict:
    start = int(raw["start_time"])
    end = int(raw["end_time"])
    posture = raw.get("main_posture")
    series = sorted(
        ({"epoch_s": p["epoch_s"], "bpm": p.get("bpm") or None}
         for p in hr_points
         if start <= p["epoch_s"] <= end),
        key=lambda x: x["epoch_s"],
    )
    apple_zones = compute_apple_zones(series, hrmax, zone_source)
    return {
        "schema_version": "1.0",
        "exported_at": dt.datetime.now(dt.timezone.utc).isoformat(timespec="seconds").replace("+00:00", "Z"),
        "source": {
            "vendor": "xiaomi_mi_fitness",
            "device": "小米手环10 陶瓷版",
            "record_ref": None,
            "sport_type_code": raw.get("proto_type"),
            "sport_label": "pool_swim" if raw.get("proto_type") == SWIM_PROTO else "unknown",
            "timezone_offset_s": offset_s,
        },
        "workout": {
            "start_at": iso(start, offset_s),
            "end_at": iso(end, offset_s),
            "duration_s": num(raw.get("duration")),
            "distance_m": num(raw.get("distance")),
            "active_energy_kcal": num(raw.get("calories")),
            "total_energy_kcal": num(raw.get("total_cal")),
            "avg_heart_rate_bpm": num(raw.get("avg_hrm")),
            "max_heart_rate_bpm": num(raw.get("max_hrm")),
            "min_heart_rate_bpm": num(raw.get("min_hrm")),
            "avg_pace_s_per_100m": num(raw.get("avg_pace")),
            "fastest_pace_s_per_100m": num(raw.get("max_pace")),
            "slowest_pace_s_per_100m": num(raw.get("min_pace")),
            "laps": num(raw.get("turn_count")),
            "stroke_count": num(raw.get("stroke_count")),
            "avg_stroke_frequency": num(raw.get("avg_stroke_frequency")),
            "max_stroke_frequency": num(raw.get("max_stroke_freq")),
            "avg_swolf": num(raw.get("avg_swolf")),
            "best_swolf": num(raw.get("best_swolf")),
            "main_stroke": {
                "code": posture,
                "label": STROKE_LABEL.get(posture, "unknown"),
            },
            "pool_length_m": num(raw.get("pool_width")) or None,
        },
        "heart_rate_series": series,
        "hr_zones_xiaomi": {
            "warm_up_s": num(raw.get("hrm_warm_up_duration")),
            "fat_burning_s": num(raw.get("hrm_fat_burning_duration")),
            "aerobic_s": num(raw.get("hrm_aerobic_duration")),
            "anaerobic_s": num(raw.get("hrm_anaerobic_duration")),
            "extreme_s": num(raw.get("hrm_extreme_duration")),
        },
        "hr_zones_apple": apple_zones,
        "training_metrics": {
            "aerobic_effect": num(raw.get("train_effect")),
            "anaerobic_effect": num(raw.get("anaerobic_train_effect")),
            "training_load_tl": num(raw.get("train_load")),
            "recovery_time_h": num(raw.get("recover_time")),
            "vitality": num(raw.get("vitality")),
            "training_experience_code": num(raw.get("training_experience")),
        },
        "segments": [],
        "notes": [
            "心率为分钟级采样；秒级序列待 record 文件逆向。",
            "hr_zones_xiaomi 为小米口径五段；hr_zones_apple 为按 Apple 最大心率百分比的离线预览，写入端以 Apple 系统配置为准。",
        ],
    }


def validate(payload: dict) -> list[str]:
    """Validate every workout against the schema; return human-readable errors (empty = ok)."""
    import jsonschema

    schema = json.loads(SCHEMA_PATH.read_text(encoding="utf-8"))
    errors: list[str] = []
    for i, w in enumerate(payload.get("workouts", [])):
        try:
            jsonschema.validate(w, schema)
        except jsonschema.ValidationError as exc:
            errors.append(f"workout[{i}] {list(exc.absolute_path)}: {exc.message}")
    return errors


def default_output(start: str, end: str) -> Path:
    tag = f"{start.replace('-', '')}" if start == end else f"{start.replace('-', '')}_{end.replace('-', '')}"
    return DEFAULT_OUT_DIR / f"swim_{tag}.json"


def main() -> int:
    ap = argparse.ArgumentParser(description="Export Mi Fitness swim records to the standard bridge JSON.")
    ap.add_argument("start", help="起始日 YYYY-MM-DD（本地）")
    ap.add_argument("end", nargs="?", help="结束日 YYYY-MM-DD（本地，含）；缺省与起始日同日")
    ap.add_argument("--distance", type=float, default=None, help="只保留该距离(米)的记录")
    ap.add_argument("--hrmax", type=int, default=None, help="手动最大心率(bpm, 100–220)；Apple 区间预览优先用此值")
    ap.add_argument("--age", type=int, default=None, help="年龄；与 --sex 配合估算最大心率")
    ap.add_argument("--sex", choices=["male", "female"], default=None, help="性别，配合 --age 估算")
    ap.add_argument("--json", type=Path, default=None, help="输出 JSON 路径")
    ap.add_argument("--validate", action="store_true", help="写出前用 Schema 校验每条记录")
    args = ap.parse_args()

    end = args.end or args.start

    # Apple 区间预览阈值来源：手动 HRmax > 年龄估算 > 不生成
    if args.hrmax is not None:
        if not 100 <= args.hrmax <= 220:
            print("[参数错误] --hrmax 需在 100–220 bpm 之间。", file=sys.stderr)
            return 2
        hrmax, zone_source = args.hrmax, "manual_hrmax"
    elif args.age is not None and args.sex:
        hrmax, zone_source = estimate_hrmax(args.age, args.sex), "age_estimate"
    else:
        hrmax, zone_source = None, "none"

    try:
        client = MiFit()
    except AuthError as exc:
        print(f"[登录失效] {exc}\n请先运行 relogin.py 扫码重新登录。", file=sys.stderr)
        return 2

    w = client.workouts(args.start, end)
    hr = client.heart_rate(args.start, end)
    hr_points = [{"epoch_s": r.epoch_s, "bpm": r.bpm} for r in hr.records]

    out: list[dict] = []
    for raw in w.raw:
        if raw.get("proto_type") != SWIM_PROTO:
            continue
        if args.distance is not None and float(raw.get("distance", -1)) != args.distance:
            continue
        offset = int(raw.get("timezone", 32)) * 900
        out.append(map_workout(raw, hr_points, offset, hrmax, zone_source))

    payload = {"workouts": out, "notes": w.notes + hr.notes}

    if args.validate:
        errors = validate(payload)
        if errors:
            print("[Schema 校验失败]", file=sys.stderr)
            for e in errors:
                print(f"  - {e}", file=sys.stderr)
            return 3
        print(f"[Schema 校验通过] {len(out)} 条记录")

    out_path = args.json or default_output(args.start, end)
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_text(json.dumps(payload, ensure_ascii=False, indent=2), encoding="utf-8")
    print(f"Wrote {len(out)} swim workout(s) to {out_path}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
