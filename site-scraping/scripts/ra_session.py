#!/usr/bin/env python3
"""RockAuto 会话 + 并发查询模板。

用法：
    python ra_session.py --queries queries.txt --out results.json
    python ra_session.py --queries queries.txt --out results.json --concurrency 8 --headed

queries.txt 每行一条查询，格式最好为 "年份 品牌 车型"：
    2019 nissan qashqai
    2020 mercedes-benz cla
    1996 lada niva

依赖：
    pip install playwright
    playwright install chromium
"""

from __future__ import annotations

import argparse
import json
import os
import sys
import tempfile
import time
from pathlib import Path

CATALOG_URL = "https://www.rockauto.com/en/catalog/"
SUGGEST_URL = "/catalog/searchapi.php"

DEFAULT_PROFILE = Path(tempfile.gettempdir()) / "ra_api_profile"
UA = (
    "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 "
    "(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
)

# 在页面内执行的并发查询。走浏览器自己的连接池与 Cookie。
JS_BATCH = """
async (texts) => {
  const out = [];
  for (const text of texts) {
    try {
      const r = await fetch('/catalog/searchapi.php', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({
          func: 'catalogtopbarsuggest',
          payload: JSON.stringify({
            is_search: 0, tab: 'catalog', text,
            selectedcarcode: 0, carcode: 0,
          }),
        }),
      });
      const raw = await r.text();
      let suggestions = [];
      try { suggestions = (JSON.parse(raw).Suggestions || []); } catch (e) { /* 空响应/HTML */ }
      out.push({ text, status: r.status, raw_len: raw.length,
                 cars: suggestions.filter(s => s.Type === 'Car') });
    } catch (e) {
      out.push({ text, status: -1, error: String(e), cars: [] });
    }
  }
  return out;
}
"""


def chunked(seq, n):
    for i in range(0, len(seq), n):
        yield seq[i:i + n]


def is_blocked(page) -> bool:
    """页面出现验证码输入框即为被拦。"""
    try:
        return bool(page.evaluate("!!document.querySelector('input[name=captchacode]')"))
    except Exception:
        return False


def run(queries: list[str], out_path: Path, profile: Path,
        concurrency: int, batch_pause: float, headed: bool,
        min_ok_ratio: float) -> int:
    from playwright.sync_api import sync_playwright

    done: dict[str, dict] = {}
    if out_path.exists():
        try:
            done = json.loads(out_path.read_text(encoding="utf-8"))
            print(f"断点续跑：已有 {len(done)} 条，跳过")
        except json.JSONDecodeError:
            print("已有结果文件损坏，重新开始", file=sys.stderr)

    todo = [q for q in queries if q not in done]
    if not todo:
        print("全部已完成")
        return 0

    with sync_playwright() as p:
        ctx = p.chromium.launch_persistent_context(
            str(profile),
            headless=not headed,
            args=["--disable-blink-features=AutomationControlled"],
            user_agent=UA,
        )
        page = ctx.pages[0] if ctx.pages else ctx.new_page()

        # 必须先落到目标网站，让 Cookie 生效；直接 about:blank 上 fetch 会全空
        page.goto(CATALOG_URL, wait_until="domcontentloaded", timeout=60_000)

        if is_blocked(page):
            print("!! 当前会话被要求验证码。", file=sys.stderr)
            if headed:
                print("   浏览器已打开，请手动完成验证码后按回车继续…", file=sys.stderr)
                input()
            else:
                print("   用 --headed 重新运行，人工过一次验证码。", file=sys.stderr)
                ctx.close()
                return 2

        empty = 0
        for idx, batch in enumerate(chunked(todo, concurrency), 1):
            results = page.evaluate(JS_BATCH, batch)
            for r in results:
                done[r["text"]] = {
                    "query": r["text"],
                    "status": r.get("status"),
                    "raw_len": r.get("raw_len", 0),
                    "cars": r.get("cars", []),
                }
                if not r.get("cars"):
                    empty += 1

            out_path.write_text(json.dumps(done, ensure_ascii=False, indent=1), encoding="utf-8")
            print(f"  批次 {idx}: 累计 {len(done)}/{len(queries)}，空结果 {empty}", flush=True)

            time.sleep(batch_pause)

            if idx % 20 == 0 and is_blocked(page):
                print("!! 会话中途被拦，已保存进度，请重新建立会话", file=sys.stderr)
                ctx.close()
                return 3

        ctx.close()

    total = len(done)
    ok = sum(1 for v in done.values() if v.get("cars"))
    ratio = ok / total if total else 0.0
    print(f"\n完成：{total} 条，有效 {ok} 条（{ratio:.0%}），空结果 {total - ok} 条")
    if ratio < min_ok_ratio:
        print(f"!! 有效比例低于 {min_ok_ratio:.0%}，检查查询词构造或会话状态", file=sys.stderr)
        return 1
    return 0


def main() -> int:
    ap = argparse.ArgumentParser(description="RockAuto 并发查询")
    ap.add_argument("--queries", required=True, type=Path, help="每行一条查询的文本文件")
    ap.add_argument("--out", required=True, type=Path, help="结果 JSON")
    ap.add_argument("--profile", type=Path, default=DEFAULT_PROFILE, help="持久化浏览器 profile 目录")
    ap.add_argument("--concurrency", type=int, default=8, help="并发数，实测 8 最稳")
    ap.add_argument("--batch-pause", type=float, default=0.3, help="每批之间暂停秒数")
    ap.add_argument("--headed", action="store_true", help="有头模式（首次建会话用）")
    ap.add_argument("--min-ok-ratio", type=float, default=0.20, help="有效结果比例下限")
    args = ap.parse_args()

    if not args.queries.exists():
        print(f"找不到查询文件：{args.queries}", file=sys.stderr)
        return 2

    queries = [ln.strip() for ln in args.queries.read_text(encoding="utf-8").splitlines() if ln.strip()]
    if not queries:
        print("查询文件为空", file=sys.stderr)
        return 2

    print(f"共 {len(queries)} 条查询，并发 {args.concurrency}，profile={args.profile}")
    return run(queries, args.out, args.profile, args.concurrency,
               args.batch_pause, args.headed, args.min_ok_ratio)


if __name__ == "__main__":
    raise SystemExit(main())
