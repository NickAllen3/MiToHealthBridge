#!/usr/bin/env python3
"""
小米手环游泳 RECORD (sportType=9, version=3) 解析器 + 真值对照
依据 APK 逆向:
  - FitnessDataHeader: 头 = serverDataId(7B) + 0x00 + dataValid(3B) = 11 字节
  - SwimmingRecordParser.dataTypeArray: 21 字段定义
  - OneDimenDataParser.parseOneRecord: 按 type 顺序读字段, depend(-1==0) 控制可选项
  - SportRecordBaseParser.processSportRecordList: type=1 为暂停段, 起始时间链式推算
用法:
  python3 parse_swim_record.py <record.bin>            # 单文件
  python3 parse_swim_record.py --compare               # 跑 records/ 下三条并对照 workouts.json
"""
import struct, sys, json, os
from datetime import datetime, timezone, timedelta

HDR_LEN = 11

# (type, byteCount, supportVersion, depend, countsType)
TYPES = [
    (-1, 1, 1, False, None),   # 0 段类型 0=数据 1=暂停
    (1, 4, 1, False, None),    # 1 结束时间戳(epoch 秒)
    (11, 1, 1, False, None),   # 2 主泳姿
    (12, 2, 1, False, None),   # 3 配速
    (13, 2, 1, False, None),   # 4 SWOLF
    (9, 2, 1, True, None),      # 5 距离(m, 依赖段类型==0)
    (2, 2, 1, True, None),      # 6 卡路里
    (16, 2, 1, True, None),     # 7 划数
    (10, 2, 1, True, None),     # 8 心率
    (17, 1, 1, True, None),     # 9 蝶泳划频
    (18, 1, 1, True, None),     # 10 仰泳划频
    (19, 1, 1, True, None),     # 11 自由泳划频
    (20, 1, 1, True, None),     # 12 蛙泳划频
    (21, 1, 1, True, None),     # 13 未知泳姿划频
    (22, 1, 1, True, None),     # 14 划频
    (3, 2, 2, True, None),      # 15 总卡路里
    (81, 1, 3, True, None),     # 16 蛙泳滑行时长(本批无效)
    (82, 1, 3, True, None),     # 17 蛙泳呼吸角度(无效)
    (83, 1, 3, True, None),      # 18 自由泳呼吸角度(无效)
    (84, 2, 3, True, None),     # 19 蛙泳俯仰角(无效)
    (85, 4, 3, True, None),     # 20 心率点数
    (86, 1, 3, True, 85),       # 21 秒级心率数组 (N=type85)
]
FMT = {1: "<B", 2: "<H", 4: "<I"}
POSTURES = {-1: "未知", 0: "混合", 1: "蛙泳", 2: "自由泳", 3: "仰泳", 4: "蝶泳"}


def parse_valid(data_valid, version):
    out, i = {}, 0
    for t, bc, sv, dep, ct in TYPES:
        if t < 0:
            continue
        if sv > version:
            out[t] = False
        else:
            out[t] = bool(data_valid[i // 8] & (1 << (7 - i % 8)))
            i += 1
    return out


def parse(path, verbose=True):
    data = open(path, "rb").read()
    start_ts, tz15, ver, sport = struct.unpack_from("<IBBB", data, 0)
    data_valid = data[8:HDR_LEN]
    valid = parse_valid(data_valid, ver)
    body = data[HDR_LEN:]

    record_count, body_start = struct.unpack_from("<II", body, 0)
    pos, segs = 8, []
    cur = body_start
    pause_cur = body_start
    for idx in range(record_count):
        rec = {"start": cur, "end": None}
        for t, bc, sv, dep, ct in TYPES:
            if sv > ver:
                continue
            if dep and rec.get(-1) != 0:
                continue
            if ct is not None:
                n = rec.get(ct, 0) or 0
                rec[t] = list(body[pos:pos + bc * n])
                pos += bc * n
            else:
                if pos + bc > len(body):
                    raise ValueError(f"记录{idx} type{t} 越界 pos={pos}/{len(body)}")
                rec[t] = struct.unpack_from(FMT[bc], body, pos)[0]
                pos += bc
        rec["end"] = rec.get(1, cur)
        if rec.get(-1) == 1:
            rec["kind"] = "pause"
            rec["start"] = pause_cur
            pause_cur = rec["end"]
        else:
            rec["kind"] = "data"
        rec["duration"] = rec["end"] - rec["start"]
        cur = rec["end"]
        rec["index"] = idx
        segs.append(rec)

    consumed = pos == len(body)
    laps = [s for s in segs if s["kind"] == "data"]
    pauses = [s for s in segs if s["kind"] == "pause"]

    hr_all = []
    for s in laps:
        for k, h in enumerate(s.get(86) or []):
            hr_all.append((s["start"] + k, h))
    hr_vals = [h for _, h in hr_all if h > 0]

    result = {
        "file": os.path.basename(path),
        "size": len(data),
        "start": start_ts, "tz_min": tz15 * 15, "version": ver, "sport": sport,
        "data_valid": data_valid.hex(),
        "record_count": record_count,
        "consumed_exact": consumed,
        "bytes_left": len(body) - pos,
        "laps": len(laps), "pauses": len(pauses),
        "dist_sum": sum(s.get(9) or 0 for s in laps),
        "dist_last": (laps[-1].get(9) if laps else None),
        "stroke_sum": sum(s.get(16) or 0 for s in laps),
        "cal_sum": sum(s.get(2) or 0 for s in laps),
        "total_cal": (laps[-1].get(3) if laps else None),
        "duration": segs[-1]["end"] - body_start if segs else 0,
        "hr_points": len(hr_all),
        "hr_min": min(hr_vals) if hr_vals else None,
        "hr_max": max(hr_vals) if hr_vals else None,
        "hr_avg": round(sum(hr_vals) / len(hr_vals)) if hr_vals else None,
        "segments": segs, "hr": hr_all,
    }

    if verbose:
        print(f"== {result['file']} ({len(data)}B) ==")
        print(f"  start={start_ts} ({datetime.fromtimestamp(start_ts, timezone.utc).strftime('%Y-%m-%d %H:%M UTC')}) "
              f"tz={tz15*15}min ver={ver} sport={sport} valid={data_valid.hex()}")
        leftover = "完全吻合" if consumed else f"剩余{result['bytes_left']}"
        print(f"  记录条数={record_count}  消耗字节={leftover}")
        for s in segs:
            arr = s.get(86) or []
            print(f"  段{s['index']:2d} {s['kind']:5s} {s['duration']:5d}s  "
                  f"start={s['start']} end={s['end']}  dist={s.get(9)} 划数={s.get(16)} "
                  f"hr={s.get(10)} 泳姿={POSTURES.get(s.get(11),'?')} "
                  f"hrN={s.get(85)} 心率[{len(arr)}] {arr[:6]}")
        print(f"  → 数据段={len(laps)} 暂停={len(pauses)} 距离(求和)={result['dist_sum']}m "
              f"末段距离={result['dist_last']} 划数和={result['stroke_sum']} "
              f"卡路里和={result['cal_sum']} 总卡={result['total_cal']}")
        print(f"  → 时长={result['duration']}s  秒级心率点={result['hr_points']} "
              f"min={result['hr_min']} max={result['hr_max']} avg={result['hr_avg']}")
        print()
    return result


def compare():
    base = os.path.dirname(os.path.abspath(__file__))
    workouts = {w["start_epoch_s"]: w for w in json.load(open(os.path.join(base, "workouts.json")))["records"]}
    detail = {}
    try:
        for w in json.load(open(os.path.join(base, "detail.json")))["raw"]:
            ww = w.get("workout", {})
            if ww.get("start_time"):
                detail[ww["start_time"]] = ww
    except FileNotFoundError:
        pass
    rows = []
    for fn in sorted(os.listdir(os.path.join(base, "records"))):
        if fn.endswith(".bin"):
            r = parse(os.path.join(base, "records", fn), verbose=True)
            w = workouts.get(r["start"])
            rows.append((r, w))

    print("=" * 104)
    print(f"{'样本':16} {'指标':10} {'解析值':>10} {'云端摘要':>10} {'判定':>6}")
    print("-" * 104)
    for r, w in rows:
        if not w:
            print(f"{r['file']} 未在 workouts.json 中按 start 匹配")
            continue
        dw = detail.get(r["start"], {})
        checks = [
            ("距离m", r["dist_sum"], w["distance_m"]),
            ("时长s", r["duration"], w["duration_s"]),
            ("最高心率", r["hr_max"], w["max_hr_bpm"]),
            ("平均心率", r["hr_avg"], w["avg_hr_bpm"]),
            ("划数", r["stroke_sum"], dw.get("stroke_count") or 0),
            ("趟数", r["laps"], dw.get("turn_count") or 0),
        ]
        for name, got, exp in checks:
            ok = "✓" if got is not None and abs(got - exp) <= max(2, exp * 0.05) else "✗"
            print(f"{r['file']:16} {name:10} {str(got):>10} {str(exp):>10} {ok:>6}")
        print(f"{r['file']:16} 字节对齐: {'✓ 完全吻合' if r['consumed_exact'] else '✗ 有剩余'}  "
              f"趟数={r['laps']} 暂停={r['pauses']} 心率点={r['hr_points']}/时长={r['duration']}s")
        print("-" * 104)


if __name__ == "__main__":
    if "--compare" in sys.argv:
        compare()
    else:
        parse(sys.argv[1])
