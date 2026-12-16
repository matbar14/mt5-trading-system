#!/usr/bin/env python3
"""Telegram trade & statistics notifier for MT5 EA journals (ImpulseStopFlip / MicroProfileFVG).

Supports BOTH:
  1. Bot API: TG_BOT_TOKEN + TG_CHAT_ID
  2. User MTProto (Telethon): TG_API_ID + TG_API_HASH + TG_PHONE (+ TG_TARGET, default 'me')

Usage:
  .venv/bin/python3 research/tg_notifier.py --tg-send-code
  .venv/bin/python3 research/tg_notifier.py --tg-sign-in 12345
  .venv/bin/python3 research/tg_notifier.py --test
  .venv/bin/python3 research/tg_notifier.py --daemon 5 --summary-hour 18
"""
from __future__ import annotations

import argparse
import asyncio
import csv
import datetime as dt
import html
import json
import os
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
DEFAULT_WATCH_DIR = Path.home() / ".mt5/drive_c/users/asm/AppData/Roaming/MetaQuotes/Terminal/Common/Files"
STATE_FILE = ROOT / "research" / ".tg_state.json"
AUTH_FILE = ROOT / "research" / ".tg_auth.json"
SESSION_PATH = ROOT / "research" / ".tg_user"
ENV_FILE = ROOT / ".tg.env"


def load_env_file() -> None:
    if not ENV_FILE.exists():
        return
    for raw in ENV_FILE.read_text(encoding="utf-8", errors="ignore").splitlines():
        line = raw.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        k, v = line.split("=", 1)
        os.environ.setdefault(k.strip(), v.strip().strip('"').strip("'"))


class TelegramSender:
    """Unified sender via Telethon (MTProto user session) or Bot API."""

    def __init__(self, dry_run: bool = False) -> None:
        self.dry_run = dry_run
        self.token = os.environ.get("TG_BOT_TOKEN", "")
        self.chat_id = os.environ.get("TG_CHAT_ID", "")
        self.api_id = os.environ.get("TG_API_ID", "")
        self.api_hash = os.environ.get("TG_API_HASH", "")
        self.target = os.environ.get("TG_TARGET", "me")
        self._client = None
        self._loop = None

    def use_telethon(self) -> bool:
        return bool(self.api_id and self.api_hash and not self.token)

    def _ensure_client(self):
        if self._client is not None:
            return self._client
        from telethon import TelegramClient
        self._loop = asyncio.new_event_loop()
        asyncio.set_event_loop(self._loop)
        client = TelegramClient(str(SESSION_PATH), int(self.api_id), self.api_hash, loop=self._loop)
        self._loop.run_until_complete(client.connect())
        if not self._loop.run_until_complete(client.is_user_authorized()):
            raise RuntimeError("Telethon session not authorized yet. Run --tg-send-code and --tg-sign-in.")
        self._client = client
        return client

    def send(self, text: str) -> bool:
        if self.dry_run:
            print("--- [TG DRY-RUN] ---")
            print(text)
            return True

        if self.use_telethon():
            try:
                client = self._ensure_client()
                target = int(self.target) if self.target.lstrip("-").isdigit() else self.target
                self._loop.run_until_complete(
                    client.send_message(target, text, parse_mode="html", link_preview=False)
                )
                return True
            except Exception as e:
                print(f"Telethon send error: {e}")
                self.close()
                return False

        if not self.token or not self.chat_id:
            print("TG_BOT_TOKEN/TG_CHAT_ID or TG_API_ID/TG_API_HASH not configured")
            return False

        url = f"https://api.telegram.org/bot{self.token}/sendMessage"
        payload = urllib.parse.urlencode({
            "chat_id": self.chat_id,
            "text": text,
            "parse_mode": "HTML",
            "disable_web_page_preview": "true",
        }).encode("utf-8")
        req = urllib.request.Request(url, data=payload, method="POST")
        try:
            with urllib.request.urlopen(req, timeout=10) as resp:
                data = json.loads(resp.read().decode("utf-8", errors="replace"))
                return bool(data.get("ok"))
        except (urllib.error.URLError, TimeoutError, json.JSONDecodeError) as e:
            print(f"Telegram Bot API error: {e}")
            return False

    def close(self) -> None:
        if self._client is not None and self._loop is not None:
            try:
                self._loop.run_until_complete(self._client.disconnect())
            except Exception:
                pass
        self._client = None
        if self._loop is not None:
            try:
                self._loop.close()
            except Exception:
                pass
            self._loop = None


async def telethon_send_code(api_id: int, api_hash: str, phone: str) -> None:
    from telethon import TelegramClient
    client = TelegramClient(str(SESSION_PATH), api_id, api_hash)
    await client.connect()
    try:
        if await client.is_user_authorized():
            print("Already authorized! Sending test message...")
            await client.send_message("me", "✅ MT5 Notifier уже авторизован.")
            return
        sent = await client.send_code_request(phone)
        AUTH_FILE.write_text(json.dumps({"phone": phone, "phone_code_hash": sent.phone_code_hash}), encoding="utf-8")
        AUTH_FILE.chmod(0o600)
        print(f"Code sent to {phone} (type={type(sent.type).__name__}). Run --tg-sign-in <CODE>")
    finally:
        await client.disconnect()


async def telethon_sign_in(api_id: int, api_hash: str, code: str, password: str = "") -> None:
    from telethon import TelegramClient
    from telethon.errors import SessionPasswordNeededError
    if not AUTH_FILE.exists():
        raise RuntimeError("Run --tg-send-code first")
    auth = json.loads(AUTH_FILE.read_text(encoding="utf-8"))
    client = TelegramClient(str(SESSION_PATH), api_id, api_hash)
    await client.connect()
    try:
        try:
            await client.sign_in(phone=auth["phone"], code=code, phone_code_hash=auth["phone_code_hash"])
        except SessionPasswordNeededError:
            if not password:
                print("2FA_REQUIRED: account has 2FA cloud password. Re-run with --tg-password <PASS>")
                return
            await client.sign_in(password=password)
        AUTH_FILE.unlink(missing_ok=True)
        await client.send_message("me", "🤖 <b>MT5 Trade Notifier подключён</b> (Saved Messages)", parse_mode="html")
        print("Signed in successfully and sent welcome message to Saved Messages!")
    finally:
        await client.disconnect()


def parse_journal_rows(path: Path) -> list[dict[str, str]]:
    try:
        raw = path.read_text(encoding="utf-8", errors="replace")
    except OSError:
        return []
    lines = [ln for ln in raw.splitlines() if ln.strip()]
    if len(lines) <= 1:
        return []
    return list(csv.DictReader(lines, delimiter=";"))


def compute_stats(rows: list[dict[str, str]], day_prefix: str) -> dict:
    in_comments: dict[str, str] = {}
    day_n = day_w = 0
    day_net = 0.0
    all_n = all_w = 0
    gross_p = gross_l = 0.0
    best = float("-inf")
    worst = float("inf")

    for r in rows:
        pid = (r.get("pos_id") or r.get("position_id") or "").strip()
        entry = (r.get("entry") or "").strip()
        if entry == "in":
            in_comments[pid] = (r.get("comment") or "").strip()
        elif entry in ("out", "inout"):
            prof = float(r.get("profit") or 0.0)
            comm = float(r.get("comm") or r.get("commission") or 0.0)
            swap = float(r.get("swap") or 0.0)
            net = prof + comm + swap
            all_n += 1
            if net > 0:
                all_w += 1
                gross_p += net
            else:
                gross_l += abs(net)
            if (r.get("time") or "").startswith(day_prefix):
                day_n += 1
                if net > 0:
                    day_w += 1
                day_net += net
                best = max(best, net)
                worst = min(worst, net)

    pf = (gross_p / gross_l) if gross_l > 0 else (99.0 if gross_p > 0 else 0.0)
    return {
        "in_comments": in_comments,
        "day_n": day_n,
        "day_w": day_w,
        "day_net": day_net,
        "all_n": all_n,
        "all_w": all_w,
        "all_net": gross_p - gross_l,
        "pf": pf,
        "best": best if day_n > 0 else 0.0,
        "worst": worst if day_n > 0 else 0.0,
    }


def extract_meta(path: Path) -> tuple[str, str]:
    parts = path.stem.split("_")
    ea = parts[0] if parts else "EA"
    sym = parts[1] if len(parts) > 1 else "SYMBOL"
    return ea, sym


def format_deal_message(path: Path, row: dict[str, str], all_rows: list[dict[str, str]]) -> str:
    ea, sym = extract_meta(path)
    t_str = (row.get("time") or "").strip()
    stats = compute_stats(all_rows, t_str[:10])

    pid = (row.get("pos_id") or row.get("position_id") or "").strip()
    entry = (row.get("entry") or "").strip()
    side = (row.get("type") or "").upper()
    vol = (row.get("vol") or row.get("volume") or "0").strip()
    px = (row.get("price") or "").strip()
    cmt = (row.get("comment") or stats["in_comments"].get(pid) or "").strip()

    if entry == "in":
        icon = "🔄" if "FLIP" in cmt else ("🟢" if side == "BUY" else "🔴")
        return (
            f"{icon} <b>{html.escape(ea)} · {html.escape(sym)}</b>\n"
            f"Вход: <b>{html.escape(side)} {html.escape(vol)}</b> @ <code>{html.escape(px)}</code>\n"
            f"Сигнал: <code>{html.escape(cmt or 'INIT')}</code> · #{html.escape(pid)}\n"
            f"Время: <code>{html.escape(t_str)}</code>"
        )

    prof = float(row.get("profit") or 0.0)
    comm = float(row.get("comm") or row.get("commission") or 0.0)
    swap = float(row.get("swap") or 0.0)
    net = prof + comm + swap
    icon = "✅" if net >= 0 else "❌"
    day_wr = (stats["day_w"] / stats["day_n"] * 100.0) if stats["day_n"] else 0.0
    all_wr = (stats["all_w"] / stats["all_n"] * 100.0) if stats["all_n"] else 0.0

    return (
        f"{icon} <b>{html.escape(ea)} · {html.escape(sym)}</b> — закрытие #{html.escape(pid)}\n"
        f"Сделка: <b>{net:+.2f} USD</b> ({html.escape(vol)} @ <code>{html.escape(px)}</code>)\n"
        f"Сегодня: <b>{stats['day_net']:+.2f} USD</b> ({stats['day_n']} сд., {day_wr:.0f}% win)\n"
        f"Всего: <b>{stats['all_net']:+.2f} USD</b> (PF {stats['pf']:.2f}, {all_wr:.0f}% win)\n"
        f"Время: <code>{html.escape(t_str)}</code>"
    )


def format_daily_summary(path: Path, rows: list[dict[str, str]], day_prefix: str) -> str | None:
    stats = compute_stats(rows, day_prefix)
    if stats["day_n"] == 0:
        return None
    ea, sym = extract_meta(path)
    day_wr = stats["day_w"] / stats["day_n"] * 100.0
    all_wr = (stats["all_w"] / stats["all_n"] * 100.0) if stats["all_n"] else 0.0
    icon = "📈" if stats["day_net"] >= 0 else "📉"
    return (
        f"{icon} <b>Итог дня {html.escape(day_prefix)} · {html.escape(ea)} ({html.escape(sym)})</b>\n"
        f"За день: <b>{stats['day_net']:+.2f} USD</b> ({stats['day_n']} сд., {day_wr:.1f}% win)\n"
        f"Лучшая / худшая: <code>{stats['best']:+.2f}</code> / <code>{stats['worst']:+.2f}</code> USD\n"
        f"Накоплено: <b>{stats['all_net']:+.2f} USD</b> (PF {stats['pf']:.2f}, {stats['all_n']} сд., {all_wr:.1f}% win)"
    )


def load_state() -> dict:
    if STATE_FILE.exists():
        try:
            return json.loads(STATE_FILE.read_text(encoding="utf-8"))
        except json.JSONDecodeError:
            pass
    return {"offsets": {}, "last_summary_day": ""}


def save_state(state: dict) -> None:
    STATE_FILE.write_text(json.dumps(state, indent=2), encoding="utf-8")


def poll_once(
    watch_dir: Path,
    patterns: list[str],
    sender: TelegramSender,
    state: dict,
    from_start: bool,
    summary_hour: int,
) -> None:
    offsets: dict[str, int] = state.setdefault("offsets", {})
    files: list[Path] = []
    for pat in patterns:
        files.extend(sorted(watch_dir.glob(pat)))

    changed = False
    for path in files:
        if "_Diag_" in path.name:
            continue
        rows = parse_journal_rows(path)
        key = str(path)
        if key not in offsets:
            offsets[key] = 0 if from_start else len(rows)
            changed = True
            if not from_start:
                continue

        prev = offsets[key]
        if len(rows) < prev:
            prev = 0
        if len(rows) > prev:
            for idx in range(prev, len(rows)):
                msg = format_deal_message(path, rows[idx], rows[: idx + 1])
                sender.send(msg)
            offsets[key] = len(rows)
            changed = True

    if summary_hour >= 0:
        now = dt.datetime.now()
        today_mt5 = now.strftime("%Y.%m.%d")
        if now.hour >= summary_hour and state.get("last_summary_day") != today_mt5:
            sent_any = False
            for path in files:
                if "_Diag_" in path.name:
                    continue
                rows = parse_journal_rows(path)
                msg = format_daily_summary(path, rows, today_mt5)
                if msg:
                    sender.send(msg)
                    sent_any = True
            if sent_any:
                state["last_summary_day"] = today_mt5
                changed = True

    if changed and not sender.dry_run:
        save_state(state)


def main() -> int:
    load_env_file()
    ap = argparse.ArgumentParser()
    ap.add_argument("--watch-dir", type=Path, default=DEFAULT_WATCH_DIR)
    ap.add_argument("--patterns", default="ImpulseStopFlip_*.csv,MicroProfileFVG_*.csv")
    ap.add_argument("--daemon", type=int, default=0, help="Poll interval seconds (0 = once)")
    ap.add_argument("--summary-hour", type=int, default=18, help="Local hour to send daily summary (-1 disables)")
    ap.add_argument("--from-start", action="store_true", help="Replay existing deals on first run")
    ap.add_argument("--dry-run", action="store_true", help="Print messages without calling Telegram")
    ap.add_argument("--test", action="store_true", help="Send a test connection message and exit")
    ap.add_argument("--tg-send-code", action="store_true", help="Request Telegram login code for TG_PHONE")
    ap.add_argument("--tg-sign-in", default="", help="Complete Telethon sign-in with login code")
    ap.add_argument("--tg-password", default="", help="Optional 2FA cloud password for sign-in")
    args = ap.parse_args()

    if args.tg_send_code:
        asyncio.run(telethon_send_code(int(os.environ["TG_API_ID"]), os.environ["TG_API_HASH"], os.environ["TG_PHONE"]))
        return 0

    if args.tg_sign_in:
        asyncio.run(telethon_sign_in(int(os.environ["TG_API_ID"]), os.environ["TG_API_HASH"], args.tg_sign_in.strip(), args.tg_password))
        return 0

    sender = TelegramSender(dry_run=args.dry_run)
    patterns = [p.strip() for p in args.patterns.split(",") if p.strip()]

    try:
        if args.test:
            ok = sender.send(f"🤖 <b>MT5 Notifier подключён</b>\nПапка: <code>{html.escape(str(args.watch_dir))}</code>")
            return 0 if ok else 1

        state = {"offsets": {}, "last_summary_day": ""} if args.from_start else load_state()

        if args.daemon > 0:
            print(f"Watching {args.watch_dir} ({patterns}) every {args.daemon}s...", flush=True)
            while True:
                poll_once(args.watch_dir, patterns, sender, state, args.from_start, args.summary_hour)
                args.from_start = False
                time.sleep(args.daemon)
        else:
            poll_once(args.watch_dir, patterns, sender, state, args.from_start, args.summary_hour)
    finally:
        sender.close()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
