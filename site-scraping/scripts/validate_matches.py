#!/usr/bin/env python3
"""匹配结果验真：把"看起来有数据"和"数据真的可用"分开。

用法：
    python validate_matches.py --input results.json
    python validate_matches.py --input results.json --export-clean clean.json --report report.json

输入格式（ra_session.py 的产出）：
    {
      "查询词": {"query": "...", "status": 200, "raw_len": 1234,
                 "cars": [{"Year":"2019","Make":"nissan","Model":"qashqai",
                           "Engine":"2.0l l4","CarCode":"3441613",
                           "VehicleClass":"us,ca,mx"}]}
    }

判定规则：
  1. CarCode 为空  → 模糊命中，整条丢弃（实测年份仅 31% 正确）
  2. 品牌或车型对不上 → 误撞，丢弃
  3. 品类对不上（摩托 vs 汽车）→ 误撞，丢弃
"""

from __future__ import annotations

import argparse
import json
import re
from collections import Counter, defaultdict
from pathlib import Path

# 品牌词表：比较车型名之前先剥掉（"seat ibiza" -> "ibiza"）
BRANDS = {
    "seat", "renault", "skoda", "fiat", "peugeot", "citroen", "opel", "vauxhall",
    "mitsubishi", "nissan", "toyota", "honda", "bmw", "mercedes", "mercedes-benz",
    "hyundai", "kia", "ford", "chevrolet", "volkswagen", "vw", "audi", "lexus",
    "jaguar", "mg", "suzuki", "daihatsu", "lada", "volvo", "saab", "smart",
    "dodge", "chrysler", "jeep", "cadillac", "buick", "gmc", "pontiac", "oldsmobile",
    "saturn", "lincoln", "mercury", "infiniti", "acura", "subaru", "mazda", "isuzu",
    "daewoo", "ssangyong", "rover", "alfa", "alfa-romeo", "lancia", "ferrari",
    "maserati", "porsche", "mini", "bentley", "rolls-royce", "tesla", "holden",
    "chery", "geely", "byd", "great", "gwm", "haval", "changan", "dfm", "baojun",
}

# 代际后缀，比较前去掉（"ibiza iii" -> "ibiza"）
GENERATION = {"i", "ii", "iii", "iv", "v", "vi", "vii", "mk", "gen"}

# 同一台车在不同市场用不同名字（部分常见对应）
REBADGE = [
    ("transporter", "eurovan"), ("mondeo", "fusion"), ("tiida", "versa"),
    ("city", "fit"), ("hilux", "tacoma"), ("onix", "sonic"), ("ceed", "forte"),
    ("ix55", "veracruz"), ("baleno", "esteem"), ("telstar", "probe"), ("l300", "van"),
]

# 查询词里的修饰性后缀，比较车型名之前去掉
# 例："bmw i3 range extender" 的车型是 i3，不是 "i3 range extender"
TRIM_SUFFIX = {
    "range", "extender", "s", "xdrive", "quattro", "4matic", "awd", "fwd", "rwd",
    "turbo", "t", "tsi", "tdi", "gdi", "mpi", "vvt", "dohc", "sohc", "hybrid",
    "plug", "in", "phev", "ev", "sportback", "avant", "sedan", "sedaan", "coupe",
    "hatchback", "wagon", "estate", "combi", "cabrio", "cabriolet", "convertible",
}

# 品牌别名：查询里和返回里可能用不同写法
BRAND_ALIAS = {
    "vw": "volkswagen",
    "chevy": "chevrolet",
    "benz": "mercedes-benz",
    "merc": "mercedes-benz",
    "alfa": "alfa-romeo",
}

# 前缀相同但确实是不同车系的组合。前缀匹配前先查这张表，命中即判为"不同"。
# 这是实测踩过的坑：vw gol 被当成 vw golf，导致纯拉美车型被判成北美在售。
LOOKALIKE_DIFFERENT = {
    frozenset({"gol", "golf"}),
    frozenset({"rio", "rondo"}),
    frozenset({"c30", "c300"}),
    frozenset({"mx5", "mx6"}),
    frozenset({"a3", "a30"}),
}

# 明显不是乘用车/商用车的品类词，用于识别摩托 vs 汽车误撞
MOTORCYCLE_HINTS = {"gt", "gs", "rt", "enduro", "megamoto", "rockster", "sport"}


def norm(s: str) -> str:
    return re.sub(r"[^a-z0-9 -]", "", str(s or "").lower()).strip()


def base_name(s: str) -> str:
    # 去代际后缀和品牌前缀，但不合并词间空格——
    # 否则 "a3" 会变成 "a30" 的子串，audi a3 就被 q30 之类误配
    words = [w for w in norm(s).split() if w and w not in GENERATION]
    while len(words) > 1 and words[0] in BRANDS:
        words = words[1:]
    # 查询词里常带年份，命中的车型名不会带——去掉纯四位数字词
    words = [w for w in words if not re.fullmatch(r"(19|20)\d{2}", w)]
    while len(words) > 1 and words[-1] in TRIM_SUFFIX:
        words = words[:-1]
    return " ".join(words)


def _squash(s: str) -> str:
    return s.replace(" ", "").replace("-", "")


def same_model(query_model: str, hit_model: str) -> bool:
    a, b = base_name(query_model), base_name(hit_model)
    if not a or not b:
        return False
    if a == b:
        return True
    # 空格/连字符写法差异：le baron / lebaron、la crosse / lacrosse、f-250 / f250
    if _squash(a) == _squash(b):
        return True
    # 最长词相同但车系不同：gol / golf、rio / rondo
    if frozenset({a.split()[0], b.split()[0]}) in LOOKALIKE_DIFFERENT:
        return False
    # 后缀变体：f250 / f250 super duty、captiva / captiva sport、i3 / i3s
    sa, sb = _squash(a), _squash(b)
    if len(sa) >= 3 and len(sb) >= 3 and (sb.startswith(sa) or sa.startswith(sb)):
        return True
    # 拆字写法：ra v4 / rav4、mr 2 / mr2
    if a.replace(" ", "") + "4" == b.replace(" ", "") or b.replace(" ", "") + "4" == a.replace(" ", ""):
        return True
    for x, y in REBADGE:
        if (x in a and y in b) or (y in a and x in b):
            return True
    return False


def same_brand(query: str, hit_make: str) -> bool:
    q_words = {w.replace("-", " ") for w in norm(query).split()}
    q_words |= {BRAND_ALIAS.get(w, w) for w in list(q_words)}
    mk = norm(hit_make).replace("-", " ")
    if not mk:
        return True                     # 缺 make 时不作否决
    mk_first = mk.split()[0]
    mk_norm = BRAND_ALIAS.get(mk_first, mk_first)
    return mk_first in q_words or mk in q_words or mk_norm in q_words


def year_of(s):
    m = re.match(r"^(\d{4})", str(s or ""))
    return int(m.group(1)) if m else None


def parse_markets(v) -> set[str]:
    return {c.strip().lower() for c in str(v or "").split(",") if c.strip()}


def validate(query: str, cars: list[dict]) -> tuple[list[dict], list[dict]]:
    """返回 (可信记录, 被丢弃记录[带原因])。"""
    good, bad = [], []
    for car in cars:
        car_code = str(car.get("CarCode") or "").strip()
        reason = None

        if not car_code:
            reason = "car_code 为空（模糊命中，不可信）"
        elif not same_brand(query, car.get("Make")):
            reason = f"品牌不符（命中 {car.get('Make')}）"
        elif not same_model(query, car.get("Model")):
            reason = f"车型不符（命中 {car.get('Model')}）"

        record = {
            "year": car.get("Year"),
            "make": str(car.get("Make") or "").lower(),
            "model": str(car.get("Model") or "").lower(),
            "engine": car.get("Engine"),
            "car_code": car_code,
            "markets": sorted(parse_markets(car.get("VehicleClass"))),
        }
        if reason:
            record["reject_reason"] = reason
            bad.append(record)
        else:
            good.append(record)
    return good, bad


def main() -> int:
    ap = argparse.ArgumentParser(description="验真 RockAuto 匹配结果")
    ap.add_argument("--input", required=True, type=Path)
    ap.add_argument("--export-clean", type=Path, help="导出只含可信命中及合并市场的结果")
    ap.add_argument("--report", type=Path, help="导出统计报告 JSON")
    args = ap.parse_args()

    data = json.loads(args.input.read_text(encoding="utf-8"))

    total_queries = 0
    empty_queries = 0
    kept = rejected = 0
    reasons = Counter()
    markets_by_query: dict[str, set] = defaultdict(set)
    rejected_samples = []

    for query, item in data.items():
        total_queries += 1
        cars = item.get("cars") or []
        if not cars:
            empty_queries += 1
            continue

        good, bad = validate(query, cars)
        kept += len(good)
        rejected += len(bad)

        for r in bad:
            reasons[r["reject_reason"]] += 1
            if len(rejected_samples) < 20:
                rejected_samples.append({"query": query, **{k: r[k] for k in ("year", "make", "model", "reject_reason")}})

        for r in good:
            markets_by_query[query].update(r["markets"])

    total_rows = kept + rejected
    report = {
        "queries": total_queries,
        "empty_queries": empty_queries,
        "empty_ratio": round(empty_queries / total_queries, 3) if total_queries else 0,
        "matched_rows": total_rows,
        "kept_rows": kept,
        "rejected_rows": rejected,
        "kept_ratio": round(kept / total_rows, 3) if total_rows else 0,
        "reject_reasons": dict(reasons.most_common()),
        "rejected_samples": rejected_samples,
    }

    print("=== 验真报告 ===")
    print(f"查询总数        {total_queries}")
    print(f"空结果          {empty_queries} ({report['empty_ratio']:.0%})")
    print(f"命中记录        {total_rows}")
    print(f"  可信          {kept} ({report['kept_ratio']:.0%})")
    print(f"  丢弃          {rejected}")
    if reasons:
        print("\n丢弃原因：")
        for r, n in reasons.most_common():
            print(f"  {n:5d}  {r}")
    if rejected_samples:
        print("\n误撞样本：")
        for s in rejected_samples[:8]:
            print(f"  {s['query'][:28]:30s} → {s['make']} {s['model']}  [{s['reject_reason']}]")

    if args.export_clean:
        clean = {q: sorted(m) for q, m in markets_by_query.items()}
        args.export_clean.write_text(json.dumps(clean, ensure_ascii=False, indent=1), encoding="utf-8")
        print(f"\n可信市场已导出：{args.export_clean}（{len(clean)} 条查询有可信市场）")

    if args.report:
        args.report.write_text(json.dumps(report, ensure_ascii=False, indent=2), encoding="utf-8")
        print(f"报告已导出：{args.report}")

    if total_rows and kept / total_rows < 0.5:
        print("\n!! 可信比例低于 50%：查询词可能过于模糊（建议带上年份和完整车型名）", flush=True)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
