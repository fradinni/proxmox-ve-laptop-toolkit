"""Full-screen curses builder for the PVE Laptop Toolkit (stdlib only).

Screens:
  1. Release selection (live catalog, refresh, details)
  2. Feature checklist with a detailed explanation pane and dependency handling
  3. Defaults editor (per selected feature: text, select, toggle, port-forward rules)
  4. Review + output directory
  5. Build with live progress, then a verification result screen
"""
from __future__ import annotations

import curses
import locale
import queue
import sys
import textwrap
import threading
import time
from collections import deque
from pathlib import Path
from typing import Any, Deque, Dict, List, Optional, Sequence, Tuple

from . import APP_NAME, APP_VERSION
from . import builder, features as feat, releases, state
from .releases import CatalogMeta, Release

APP_ROOT = Path(__file__).resolve().parent.parent
STEPS = ("Release", "Features", "Defaults", "Review", "Build")
SECTION_TITLES = {
    "wifi": "Wi-Fi connection defaults",
    "vm_bridge": "VM bridge & NAT defaults",
    "port_forward": "Port forwarding rules",
    "lid_sleep": "Lid close & sleep",
    "power_mgmt": "Power management",
}
SECTION_SHORT = {
    "wifi": "Wi-Fi",
    "vm_bridge": "vmbr0 / NAT",
    "port_forward": "Forwards",
    "lid_sleep": "Lid & sleep",
    "power_mgmt": "Power",
}
PHASES = ("prepare", "resolve", "download", "generate", "verify", "done")
PHASE_LABELS = {
    "prepare": "Validating selection",
    "resolve": "Resolving dependencies",
    "indexes": "Reading package indexes",
    "download": "Preparing packages",
    "generate": "Generating script + README",
    "verify": "Verifying output",
    "done": "Done",
}


def wrap_text(text: str, width: int, initial: str = "", subsequent: str = "") -> List[str]:
    if width <= 4:
        return [text[:max(1, width)]]
    out: List[str] = []
    for para in str(text).splitlines() or [""]:
        if not para.strip():
            out.append("")
            continue
        out.extend(textwrap.wrap(
            para, width=max(4, width), initial_indent=initial, subsequent_indent=subsequent or initial,
            break_long_words=True, break_on_hyphens=False,
        ) or [""])
    return out


class TUIApp:
    def __init__(self, scr: "curses._CursesWindow", rels: List[Release], meta: CatalogMeta,
                 st: Dict[str, Any], offline: bool, release_override: Optional[str],
                 output_override: Optional[str]):
        self.scr = scr
        self.rels = rels
        self.meta = meta
        self.offline = offline
        self.selected: List[str] = [f for f in feat.FEATURE_IDS if f in set(st.get("features") or [])]
        self.profile: Dict[str, Dict[str, Any]] = feat.normalize_profile(st.get("profile"))
        self.output: str = output_override or str(st.get("output") or "dist")
        self.rel: Release = self._pick_release(st.get("release_id", ""), release_override)
        self.h = 24
        self.w = 80
        self.colors = False
        self.a_dim = 0
        self.a_bold = 0
        self.a_accent = 0
        self.a_green = 0
        self.a_red = 0
        self.a_cyan = 0
        self.a_sel = 0
        self._setup_screen()

        # Screen-local state
        self.feat_cursor = 0
        self.feat_detail_scroll = 0
        self.feat_message = ""
        self.def_tab = 0
        self.def_cursor = 0
        self.def_message = ""
        self.rev_message = ""
        self.last_build: Optional[Tuple[str, Any]] = None

    # ------------------------------------------------------------------ setup
    def _setup_screen(self) -> None:
        try:
            curses.curs_set(0)
        except curses.error:
            pass
        self.scr.keypad(True)
        if curses.has_colors():
            try:
                curses.start_color()
                curses.use_default_colors()
                high = curses.COLORS >= 256
                pairs = {
                    1: 208 if high else curses.COLOR_YELLOW,   # accent
                    2: 114 if high else curses.COLOR_GREEN,    # green
                    3: 203 if high else curses.COLOR_RED,      # red
                    4: 80 if high else curses.COLOR_CYAN,      # cyan
                    5: 75 if high else curses.COLOR_BLUE,      # blue
                    6: 255 if high else curses.COLOR_WHITE,    # white
                }
                for idx, fg in pairs.items():
                    curses.init_pair(idx, fg, -1)
                self.a_accent = curses.color_pair(1) | curses.A_BOLD
                self.a_green = curses.color_pair(2)
                self.a_red = curses.color_pair(3) | curses.A_BOLD
                self.a_cyan = curses.color_pair(4)
                self.a_blue = curses.color_pair(5)
                self.a_white = curses.color_pair(6)
                self.a_sel = curses.color_pair(4) | curses.A_BOLD
                self.colors = True
            except curses.error:
                self.colors = False
        self.a_dim = curses.A_DIM
        self.a_bold = curses.A_BOLD
        if not self.colors:
            self.a_accent = curses.A_BOLD
            self.a_green = curses.A_BOLD
            self.a_red = curses.A_BOLD
            self.a_cyan = 0
            self.a_blue = 0
            self.a_white = curses.A_BOLD
            self.a_sel = curses.A_REVERSE | curses.A_BOLD

    def _pick_release(self, state_id: str, override: Optional[str]) -> Release:
        for rid in (override, state_id):
            if rid:
                rel = releases.find_release(self.rels, rid)
                if rel:
                    return rel
        for r in self.rels:
            if r.is_latest:
                return r
        return self.rels[0]

    def _resize(self) -> None:
        self.h, self.w = self.scr.getmaxyx()

    def save_state(self) -> None:
        state.save_state(self.rel.id, self.selected, self.profile, self.output)

    # ---------------------------------------------------------------- drawing
    def put(self, y: int, x: int, text: Any, attr: int = 0) -> None:
        if y < 0 or y >= self.h or x < 0 or x >= self.w:
            return
        s = str(text)
        if y == self.h - 1:
            maxn = self.w - x - 1
        else:
            maxn = self.w - x
        if maxn <= 0:
            return
        try:
            self.scr.addnstr(y, x, s, maxn, attr)
        except curses.error:
            pass

    def fill_row(self, y: int, attr: int = 0, ch: str = " ") -> None:
        if 0 <= y < self.h:
            self.put(y, 0, ch * max(1, self.w - 1), attr)

    def fill_span(self, y: int, x: int, width: int, attr: int = 0) -> None:
        if 0 <= y < self.h and width > 0:
            self.put(y, x, " " * width, attr)

    def hline(self, y: int, attr: int = 0, left: int = 0, right: Optional[int] = None) -> None:
        right = self.w - 1 if right is None else right
        n = max(1, right - left)
        self.put(y, left, "─" * n, attr)

    def vline(self, y0: int, y1: int, x: int, attr: int = 0) -> None:
        for y in range(y0, y1):
            self.put(y, x, "│", attr)

    def draw_header(self, active_step: int, info: str = "") -> None:
        self._resize()
        self.scr.erase()
        self.fill_row(0, 0)
        self.put(0, 0, "▌", self.a_accent)
        self.put(0, 2, f"{APP_NAME}", self.a_accent)
        self.put(0, 2 + len(APP_NAME) + 2, f"v{APP_VERSION}", self.a_dim)
        right = "Proxmox VE laptop bundle builder"
        if len(right) + 12 < self.w:
            self.put(0, max(0, self.w - len(right) - 2), right, self.a_dim)
        # breadcrumb
        parts: List[Tuple[str, int, int]] = []
        x = 2
        for i, name in enumerate(STEPS):
            label = f"{i + 1} {name}"
            if i == active_step:
                attr = self.a_sel
            elif i < active_step:
                attr = self.a_green
            else:
                attr = self.a_dim
            if i:
                sep = "  ›  "
                parts.append((sep, x, self.a_dim))
                x += len(sep)
            parts.append((label, x, attr))
            x += len(label)
        y = 1
        for text, px, attr in parts:
            if px >= self.w - 1:
                break
            self.put(y, px, text, attr)
        if info and x + 4 + len(info) < self.w:
            self.put(y, self.w - len(info) - 2, info, self.a_dim)
        self.hline(2, self.a_dim)

    def draw_footer(self, keys: Sequence[Tuple[str, str]], status: str = "", status_attr: int = 0) -> None:
        if status:
            self.put(self.h - 2, 1, status, status_attr or self.a_dim)
        else:
            self.fill_row(self.h - 2, 0)
        self.fill_row(self.h - 1, 0)
        x = 1
        for key, desc in keys:
            chunk = f"[{key}] "
            if x + len(chunk) + len(desc) + 2 >= self.w:
                break
            self.put(self.h - 1, x, chunk, self.a_accent)
            x += len(chunk)
            self.put(self.h - 1, x, desc, self.a_dim)
            x += len(desc)
            self.put(self.h - 1, x, "  ", 0)
            x += 2
        self.scr.refresh()

    def content_bounds(self) -> Tuple[int, int]:
        return 3, max(4, self.h - 2)

    # ----------------------------------------------------------- line prompts
    def prompt_text(self, label: str, initial: str = "", hint: str = "") -> Optional[str]:
        buf = str(initial)
        try:
            curses.curs_set(1)
        except curses.error:
            pass
        try:
            while True:
                self._resize()
                y = self.h - 2
                self.fill_row(y, 0)
                self.fill_row(self.h - 1, 0)
                self.put(y, 1, f"{label}: ", self.a_accent)
                x0 = 1 + len(label) + 2
                avail = max(4, self.w - x0 - 1)
                disp = buf if len(buf) < avail else buf[-(avail - 1):]
                self.put(y, x0, disp, self.a_white)
                cx = min(x0 + len(disp), self.w - 2)
                try:
                    self.scr.move(y, cx)
                except curses.error:
                    pass
                if hint:
                    self.put(self.h - 1, 1, hint[: max(1, self.w - 48)], self.a_dim)
                self.put(self.h - 1, max(1, self.w - 44), "Enter accept · Esc cancel", self.a_dim)
                self.scr.refresh()
                try:
                    ch = self.scr.get_wch()
                except curses.error:
                    continue
                if isinstance(ch, str):
                    if ch in ("\n", "\r"):
                        return buf
                    if ch in ("\x7f", "\b"):
                        buf = buf[:-1]
                    elif ch == "\x15":  # Ctrl-U
                        buf = ""
                    elif ch == "\x17":  # Ctrl-W
                        buf = buf.rstrip().rsplit(" ", 1)[0] if buf.strip() else ""
                    elif ch == "\x1b":
                        return None
                    elif ch == "\x03":
                        raise KeyboardInterrupt
                    elif ch.isprintable():
                        buf += ch
                else:
                    if ch in (curses.KEY_ENTER, 10, 13):
                        return buf
                    if ch in (curses.KEY_BACKSPACE, 127, 8):
                        buf = buf[:-1]
                    elif ch == curses.KEY_DC:
                        buf = ""
                    elif ch == 27:
                        return None
                    elif ch == curses.KEY_RESIZE:
                        continue
        finally:
            try:
                curses.curs_set(0)
            except curses.error:
                pass

    def message(self, text: str, attr: int = 0) -> None:
        self._resize()
        if not text:
            return
        self.put(self.h - 2, 1, text[: self.w - 2], attr or self.a_dim)
        self.scr.refresh()

    # -------------------------------------------------------- release screen
    def screen_release(self) -> str:
        cursor = max(0, next((i for i, r in enumerate(self.rels) if r.id == self.rel.id), 0))
        msg = ""
        while True:
            self.draw_header(0, info=f"{len(self.rels)} releases · {self.meta.source}")
            top, bottom = self.content_bounds()
            self.put(top, 2, "Choose the Proxmox VE release to target", self.a_bold)
            src = {
                "online": "live catalog from download.proxmox.com",
                "cache": "cached catalog",
                "builtin": "built-in fallback list",
            }.get(self.meta.source, self.meta.source)
            detail = f"{src} · fetched {self.meta.fetched_label}"
            self.put(top, self.w - len(detail) - 2 if len(detail) + 4 < self.w else 2 + 42,
                     detail, self.a_dim)
            if self.meta.warning:
                self.put(top + 1, 2, self.meta.warning[: self.w - 4], self.a_red)

            list_top = top + 2
            list_bottom = bottom - 7
            visible = max(1, list_bottom - list_top)
            if cursor < 0:
                cursor = 0
            start = 0
            if cursor >= visible:
                start = cursor - visible + 1
            for vi, idx in enumerate(range(start, min(len(self.rels), start + visible))):
                r = self.rels[idx]
                y = list_top + vi
                selected = idx == cursor
                marker = "●" if r.is_latest else "○"
                line = f" {marker}  {r.name:<22} {r.debian_name}"
                if selected:
                    self.fill_row(y, self.a_sel)
                    self.put(y, 2, line, self.a_sel)
                    extra = f"pve-manager {r.pve_manager_version or '—'}"
                    if r.iso:
                        extra += f" · {r.iso}"
                    self.put(y, max(2 + len(line) + 2, self.w - len(extra) - 2), extra, self.a_sel)
                else:
                    self.put(y, 2, line, self.a_white)
                    if r.is_latest:
                        self.put(y, 4, "●", self.a_green)
                    extra = f"pve-manager {r.pve_manager_version or '—'}"
                    self.put(y, 2 + 50, extra, self.a_dim)

            # Detail panel
            dy = list_bottom + 1
            self.hline(dy - 1, self.a_dim)
            r = self.rels[cursor] if self.rels else self.rel
            self.put(dy, 2, f"{r.name}", self.a_accent)
            if r.is_latest:
                self.put(dy, 2 + len(r.name) + 2, "latest", self.a_green)
            lines = [
                (f"Debian {r.debian_version} \"{r.debian_codename}\"", f"suite {r.suite}", r.arch),
            ]
            self.put(dy + 1, 2, f"{r.debian_name} · suite {r.suite} · arch {r.arch}", 0)
            self.put(dy + 2, 2, f"proxmox-ve {r.meta_version} · pve-manager {r.pve_manager_version or 'n/a'}"
                                f" · ISO {r.iso or 'n/a'}", self.a_dim)
            if dy + 3 < self.h - 2:
                self.put(dy + 3, 2, f"PVE repo {r.repo_url} (pve-no-subscription)", self.a_dim)
            self.draw_footer(
                [("↑↓", "choose"), ("Enter", "continue"), ("r", "refresh online"), ("q", "quit")],
                msg,
            )
            msg = ""
            ch = self.scr.getch()
            if ch == curses.KEY_UP or ch == ord("k"):
                cursor = (cursor - 1) % max(1, len(self.rels))
            elif ch == curses.KEY_DOWN or ch == ord("j"):
                cursor = (cursor + 1) % max(1, len(self.rels))
            elif ch == curses.KEY_HOME:
                cursor = 0
            elif ch == curses.KEY_END:
                cursor = len(self.rels) - 1
            elif ch in (10, 13, curses.KEY_ENTER):
                self.rel = self.rels[cursor]
                self.save_state()
                return "features"
            elif ch in (ord("r"), ord("R")):
                self.offline = False
                self._resize()
                self.fill_row(self.h - 2, 0)
                self.put(self.h - 2, 1, "Fetching the latest release catalog…", self.a_accent)
                self.scr.refresh()
                try:
                    rels, meta = releases.load_catalog(offline=False)
                    if rels:
                        keep = self.rels[cursor].id if self.rels else self.rel.id
                        self.rels, self.meta = rels, meta
                        found = next((i for i, x in enumerate(rels) if x.id == keep), 0)
                        cursor = found
                        msg = f"Catalog refreshed ({len(rels)} releases)."
                except Exception as exc:  # noqa: BLE001
                    msg = f"Refresh failed: {exc}"
            elif ch == curses.KEY_RESIZE:
                continue
            elif ch in (ord("q"), ord("Q")):
                return "quit"

    # --------------------------------------------------------- feature screen
    def _feature_rows(self) -> List[Tuple[str, Any]]:
        rows: List[Tuple[str, Any]] = []
        last_cat = None
        for f in feat.FEATURES:
            if f.category != last_cat:
                rows.append(("cat", f.category))
                last_cat = f.category
            rows.append(("feat", f))
        return rows

    def _clamp_feature_cursor(self, rows: List[Tuple[str, Any]], direction: int = 0) -> None:
        if not rows:
            return
        self.feat_cursor = max(0, min(self.feat_cursor, len(rows) - 1))
        if rows[self.feat_cursor][0] != "feat":
            # move to nearest feature row in requested direction (or down first)
            step = direction or 1
            idx = self.feat_cursor
            for _ in range(len(rows)):
                if 0 <= idx < len(rows) and rows[idx][0] == "feat":
                    self.feat_cursor = idx
                    return
                idx += step
                if not (0 <= idx < len(rows)):
                    idx = 0 if step > 0 else len(rows) - 1
            self.feat_cursor = 0

    def _remove_with_dependents(self, fid: str) -> List[str]:
        removed = [fid]
        changed = True
        while changed:
            changed = False
            for f in feat.FEATURES:
                if f.id in self.selected and f.id not in removed and any(r in removed for r in f.requires):
                    removed.append(f.id)
                    changed = True
        for f in removed:
            if f in self.selected:
                self.selected.remove(f)
        self.selected = [fid2 for fid2 in feat.FEATURE_IDS if fid2 in set(self.selected)]
        return removed

    def _add_with_requirements(self, fid: str) -> Tuple[List[str], List[str]]:
        before = set(self.selected)
        if fid not in self.selected:
            self.selected.append(fid)
        self.selected, added = feat.resolve_feature_dependencies(self.selected)
        self.selected = [f for f in feat.FEATURE_IDS if f in set(self.selected)]
        newly = [f for f in self.selected if f not in before and f != fid]
        return newly, added

    def _feature_detail_lines(self, f: feat.Feature, width: int) -> List[Tuple[str, int]]:
        lines: List[Tuple[str, int]] = []
        lines.append(("", 0))
        for ln in wrap_text(f.tagline, width):
            lines.append((ln, self.a_cyan))
        lines.append(("", 0))
        for ln in wrap_text(f.description, width):
            lines.append((ln, 0))
        lines.append(("", 0))
        lines.append(("What it adds", self.a_accent))
        for bullet in f.bullets:
            wrapped = wrap_text(bullet, max(8, width - 2), initial="• ", subsequent="  ")
            for ln in wrapped:
                lines.append((ln, 0))
        lines.append(("", 0))
        pkgs = ", ".join(f.packages) if f.packages else "none — uses base system tools"
        for ln in wrap_text(f"Offline tool packages: {pkgs}", width):
            lines.append((ln, self.a_dim))
        if f.requires:
            req = ", ".join(feat.FEATURES_BY_ID[r].title for r in f.requires if r in feat.FEATURES_BY_ID)
            for ln in wrap_text(f"Requires: {req}", width):
                lines.append((ln, self.a_dim))
        if f.configurable:
            lines.append(("", 0))
            lines.append((f"Defaults: {f.config_label} (editable on the Defaults step)", self.a_blue or self.a_cyan))
        if f.config_files:
            for ln in wrap_text("Files managed: " + ", ".join(f.config_files), width):
                lines.append((ln, self.a_dim))
        if f.notes:
            lines.append(("", 0))
            for ln in wrap_text("Note: " + f.notes, width):
                lines.append((ln, self.a_green))
        return lines

    def screen_features(self) -> str:
        rows = self._feature_rows()
        self._clamp_feature_cursor(rows, 1)
        msg = self.feat_message
        self.feat_message = ""
        while True:
            self.draw_header(1, info=f"target {self.rel.id} · {len(self.selected)} selected")
            top, bottom = self.content_bounds()
            content_h = bottom - top
            wide = self.w >= 96
            if wide:
                left_w = 42 if self.w < 120 else 48
                list_h = content_h
                x_detail = left_w + 3
                detail_w = self.w - x_detail - 2
                detail_top = top
            else:
                list_h = max(6, content_h // 2)
                x_detail = 2
                detail_w = self.w - 5
                detail_top = top + list_h + 1

            title = "Choose laptop features to include"
            self.put(top, 2, title, self.a_bold)
            list_top = top + 2
            list_rows = max(1, list_h - 2)
            # scroll window to cursor
            self._feat_offset = getattr(self, "_feat_offset", 0)
            if self.feat_cursor < self._feat_offset:
                self._feat_offset = self.feat_cursor
            if self.feat_cursor >= self._feat_offset + list_rows:
                self._feat_offset = self.feat_cursor - list_rows + 1
            self._feat_offset = max(0, min(self._feat_offset, max(0, len(rows) - list_rows)))
            for vi in range(list_rows):
                idx = self._feat_offset + vi
                if idx >= len(rows):
                    break
                kind, payload = rows[idx]
                y = list_top + vi
                if kind == "cat":
                    self.put(y, 2, f"◆ {payload}", self.a_accent)
                else:
                    f: feat.Feature = payload
                    mark = "[x]" if f.id in self.selected else "[ ]"
                    line = f" {mark} {f.icon} {f.title}"
                    if idx == self.feat_cursor:
                        if wide:
                            self.fill_span(y, 0, left_w + 1, self.a_sel)
                        else:
                            self.fill_row(y, self.a_sel, " ")
                        self.put(y, 1, line, self.a_sel)
                    else:
                        attr = self.a_white if f.id in self.selected else 0
                        self.put(y, 1, line, attr)
                    if not f.default_enabled:
                        opt_x = (left_w - 5) if wide else max(2, self.w - 9)
                        self.put(y, opt_x, "opt", self.a_sel if idx == self.feat_cursor else self.a_dim)
            if wide:
                self.vline(top + 1, bottom, left_w + 1, self.a_dim)
            else:
                self.hline(top + list_h + 1, self.a_dim)

            # Detail pane
            f: feat.Feature = rows[self.feat_cursor][1] if rows and rows[self.feat_cursor][0] == "feat" else feat.FEATURES[0]
            detail_lines = self._feature_detail_lines(f, detail_w)
            panel_h = bottom - detail_top
            max_scroll = max(0, len(detail_lines) - panel_h)
            self.feat_detail_scroll = max(0, min(self.feat_detail_scroll, max_scroll))
            # heading
            self.put(detail_top, x_detail if wide else 2, f"{f.icon} {f.title}", self.a_accent)
            body_top = detail_top + 2
            avail = max(0, bottom - body_top - (1 if max_scroll else 0))
            for i, (ln, attr) in enumerate(detail_lines[self.feat_detail_scroll:self.feat_detail_scroll + avail]):
                self.put(body_top + i, x_detail, ln, attr)
            if max_scroll:
                pct = int(100 * self.feat_detail_scroll / max_scroll) if max_scroll else 0
                self.put(bottom - 1, x_detail, f"PgUp/PgDn scroll details · {pct}%", self.a_dim)

            self.draw_footer(
                [("↑↓", "move"), ("Space", "toggle"), ("Enter", "defaults"), ("a/n", "all/none"),
                 ("r", "defaults sel."), ("Esc", "back"), ("q", "quit")],
                msg,
            )
            msg = ""
            ch = self.scr.getch()
            if ch in (curses.KEY_UP, ord("k")):
                self.feat_cursor -= 1
                self._clamp_feature_cursor(rows, -1)
                self.feat_detail_scroll = 0
            elif ch in (curses.KEY_DOWN, ord("j")):
                self.feat_cursor += 1
                self._clamp_feature_cursor(rows, 1)
                self.feat_detail_scroll = 0
            elif ch == curses.KEY_PPAGE:
                self.feat_detail_scroll = max(0, self.feat_detail_scroll - 5)
            elif ch == curses.KEY_NPAGE:
                self.feat_detail_scroll += 5
            elif ch == ord(" "):
                f = rows[self.feat_cursor][1]
                if f.id in self.selected:
                    removed = self._remove_with_dependents(f.id)
                    extra = [x for x in removed if x != f.id]
                    if extra:
                        msg = "Also disabled: " + ", ".join(feat.FEATURES_BY_ID[x].title for x in extra)
                    else:
                        msg = f"Disabled: {f.title}"
                else:
                    newly, _added = self._add_with_requirements(f.id)
                    if newly:
                        msg = "Also enabled (required): " + ", ".join(feat.FEATURES_BY_ID[x].title for x in newly)
                    else:
                        msg = f"Enabled: {f.title}"
                self.feat_detail_scroll = 0
                self.save_state()
            elif ch in (ord("a"), ord("A")):
                self.selected = list(feat.FEATURE_IDS)
                msg = "All features enabled."
                self.save_state()
            elif ch in (ord("n"), ord("N")):
                self.selected = []
                msg = "All optional features disabled (core toolkit only)."
                self.save_state()
            elif ch in (ord("r"), ord("R")):
                self.selected = feat.default_features()
                msg = "Default feature selection restored."
                self.save_state()
            elif ch in (10, 13, curses.KEY_ENTER):
                self.selected = [f for f in feat.FEATURE_IDS if f in set(self.selected)]
                self.save_state()
                self.def_tab = 0
                self.def_cursor = 0
                return "defaults"
            elif ch in (27, curses.KEY_BACKSPACE, 127):
                return "release"
            elif ch == curses.KEY_RESIZE:
                continue
            elif ch in (ord("q"), ord("Q")):
                return "quit"

    # --------------------------------------------------------- defaults screen
    def _config_tabs(self) -> List[str]:
        return [f.id for f in feat.FEATURES
                if f.id in self.selected and f.configurable and f.id in feat.CONFIG_SECTIONS]

    def _fmt_value(self, spec: feat.FieldSpec, value: Any) -> Tuple[str, int]:
        if spec.kind == "bool":
            return ("yes" if value else "no", self.a_green if value else self.a_dim)
        if spec.kind == "select":
            label = next((lbl for val, lbl in spec.choices if val == value), str(value))
            return (label, 0)
        if spec.kind == "list":
            rules = value or []
            return (f"{len(rules)} rule(s) — press Enter to edit", 0 if rules else self.a_dim)
        text = str(value or "")
        if text:
            return (text, 0)
        ph = spec.placeholder or "(empty — ask on the Proxmox host)"
        if ph and not ph.startswith("("):
            ph = "e.g. " + ph
        return (ph, self.a_dim)

    def screen_defaults(self) -> str:
        tabs = self._config_tabs()
        if not tabs:
            return "review"
        self.def_tab = max(0, min(self.def_tab, len(tabs) - 1))
        msg = self.def_message
        self.def_message = ""
        while True:
            self._resize()
            tabs = self._config_tabs()
            if not tabs:
                return "review"
            self.def_tab = max(0, min(self.def_tab, len(tabs) - 1))
            fid = tabs[self.def_tab]
            specs = feat.CONFIG_SECTIONS[fid]
            self.def_cursor = max(0, min(self.def_cursor, len(specs) - 1))
            errors = feat.validate_selected_profile(self.selected, self.profile)
            sec_errors = {k.split(".", 1)[1]: v for k, v in errors.items() if k.startswith(fid + ".")}
            other_errors = {k: v for k, v in errors.items() if not k.startswith(fid + ".")}

            self.draw_header(2, info=f"target {self.rel.id}")
            top, bottom = self.content_bounds()
            # tabs (use compact labels when the full titles do not fit)
            titles = {tid: SECTION_TITLES.get(tid, tid) for tid in tabs}
            total_w = sum(len(t) + 2 for t in titles.values()) + 2
            if total_w > self.w - 2:
                titles = {tid: SECTION_SHORT.get(tid, SECTION_TITLES.get(tid, tid)) for tid in tabs}
            tx = 2
            for i, tid in enumerate(tabs):
                label = f" {titles[tid]} "
                attr = self.a_sel if i == self.def_tab else self.a_dim
                self.put(top, tx, label, attr)
                tx += len(label) + 1
            self.hline(top + 1, self.a_dim)
            self.put(top + 2, 2, f"{SECTION_TITLES.get(fid, fid)}", self.a_bold)
            self.put(top + 2, max(4, self.w - 24), "embedded as defaults", self.a_dim)

            form_top = top + 4
            label_w = min(30, max(18, int(self.w * 0.38)))
            for i, spec in enumerate(specs):
                y = form_top + i
                selected = i == self.def_cursor
                value = self.profile[fid].get(spec.key, spec.default)
                vtext, vattr = self._fmt_value(spec, value)
                err = sec_errors.get(spec.key)
                if selected:
                    self.fill_row(y, self.a_sel, " ")
                    self.put(y, 2, f"▸ {spec.label}", self.a_sel)
                    self.put(y, 2 + label_w + 2, vtext, self.a_sel)
                else:
                    self.put(y, 4, spec.label, self.a_white)
                    self.put(y, 2 + label_w + 2, vtext, vattr)
                if err:
                    self.put(y, max(2 + label_w + 2 + len(vtext) + 2, self.w - 4), "!", self.a_red)

            # help panel
            spec = specs[self.def_cursor]
            help_top = form_top + len(specs) + 1
            self.hline(help_top - 1, self.a_dim)
            help_lines: List[Tuple[str, int]] = []
            for ln in wrap_text(spec.help, self.w - 6, initial="", subsequent=""):
                help_lines.append((ln, self.a_dim))
            if spec.kind == "text" and spec.placeholder:
                help_lines.append((f"Example: {spec.placeholder}", self.a_dim))
            err = sec_errors.get(spec.key)
            if err:
                for ln in wrap_text("Error: " + err, self.w - 6):
                    help_lines.append((ln, self.a_red))
            for i, (ln, attr) in enumerate(help_lines):
                if help_top + i < bottom - 1:
                    self.put(help_top + i, 2, ln, attr)

            # errors in other visible sections
            cross = [k for k in errors if k.split(".", 1)[0] in tabs]
            status = msg
            status_attr = 0
            if not status and cross:
                first = cross[0]
                status = f"Fix errors before continuing: {first} — {errors[first]}"
                status_attr = self.a_red
            elif not status and other_errors:
                first = next(iter(other_errors))
                status = f"Note: {first} — {other_errors[first]}"
                status_attr = self.a_red
            self.draw_footer(
                [("←→", "section"), ("↑↓", "field"), ("Enter", "edit/toggle"), ("n", "review"),
                 ("Esc", "back"), ("q", "quit")],
                status, status_attr,
            )
            msg = ""
            ch = self.scr.getch()
            if ch in (curses.KEY_LEFT, ord("h")):
                self.def_tab = (self.def_tab - 1) % len(tabs)
                self.def_cursor = 0
            elif ch in (curses.KEY_RIGHT, ord("l")):
                self.def_tab = (self.def_tab + 1) % len(tabs)
                self.def_cursor = 0
            elif ch in (curses.KEY_UP, ord("k")):
                self.def_cursor = (self.def_cursor - 1) % len(specs)
            elif ch in (curses.KEY_DOWN, ord("j")):
                self.def_cursor = (self.def_cursor + 1) % len(specs)
            elif ch in (ord(" "), 10, 13, curses.KEY_ENTER):
                spec = specs[self.def_cursor]
                value = self.profile[fid].get(spec.key, spec.default)
                if spec.kind == "bool":
                    self.profile[fid][spec.key] = not bool(value)
                    self.save_state()
                elif spec.kind == "select":
                    vals = [v for v, _ in spec.choices]
                    idx = vals.index(value) if value in vals else 0
                    self.profile[fid][spec.key] = vals[(idx + 1) % len(vals)]
                    self.save_state()
                elif spec.kind == "list":
                    new_rules = self.screen_forwards(fid)
                    if new_rules is not None:
                        self.profile[fid]["forwards"] = new_rules
                        self.save_state()
                else:
                    hint = spec.help
                    new_val = self.prompt_text(spec.label, str(value or ""), hint=hint)
                    if new_val is not None:
                        if spec.key != "ssid":
                            new_val = new_val.strip()
                        if spec.key == "country":
                            new_val = new_val.upper()
                        self.profile[fid][spec.key] = new_val
                        self.save_state()
            elif ch in (ord("n"), ord("N")):
                bad = feat.validate_selected_profile(self.selected, self.profile)
                if bad:
                    k = next(iter(bad))
                    msg = f"Fix this first: {k} — {bad[k]}"
                else:
                    return "review"
            elif ch == 27:
                return "features"
            elif ch == curses.KEY_RESIZE:
                continue
            elif ch in (ord("q"), ord("Q")):
                return "quit"

    # --------------------------------------------------- port forwarding editor
    def screen_forwards(self, fid: str) -> Optional[List[Dict[str, Any]]]:
        rules: List[Dict[str, Any]] = [dict(r) for r in (self.profile[fid].get("forwards") or [])]
        vmbr_addr = str(self.profile.get("vm_bridge", {}).get("address", "")).strip() if "vm_bridge" in self.selected else ""
        cursor = 0
        local_msg = ""
        while True:
            self._resize()
            self.draw_header(2, info="port forwarding rules")
            top, bottom = self.content_bounds()
            self.put(top, 2, "Preconfigured port forwards (applied by quick setup)", self.a_bold)
            self.put(top + 1, 2, f"vmbr0 subnet: {self.profile['vm_bridge']['address']} · "
                                  "format: protocol | external port | VM IP | VM port | comment", self.a_dim)
            header_y = top + 3
            self.put(header_y, 3, f"{' ':2} {'PROTO':<6} {'EXT':<7} {'VM IP':<16} {'INT':<7} COMMENT", self.a_accent)
            self.hline(header_y + 1, self.a_dim)
            list_top = header_y + 2
            avail = max(1, bottom - list_top - 2)
            if rules:
                cursor = max(0, min(cursor, len(rules) - 1))
            offset = 0
            if cursor >= avail:
                offset = cursor - avail + 1
            if not rules:
                self.put(list_top, 3, "No rules yet. Press [a] to add one (optional — you can also add on the host).", self.a_dim)
            for vi, idx in enumerate(range(offset, min(len(rules), offset + avail))):
                r = rules[idx]
                y = list_top + vi
                text = (f"{'▸' if idx == cursor else ' '}  {str(r.get('proto','tcp')):<6} "
                        f"{str(r.get('ext_port','')):<7} {str(r.get('vm_ip','')):<16} "
                        f"{str(r.get('int_port','')):<7} {str(r.get('comment',''))}")
                if idx == cursor:
                    self.fill_row(y, self.a_sel, " ")
                    self.put(y, 1, text, self.a_sel)
                else:
                    self.put(y, 1, text, 0)
            if rules:
                self.put(bottom - 2, 3, "Ports are exposed on the laptop's Wi-Fi IP; your router may also need forwarding.", self.a_dim)
            else:
                self.fill_row(bottom - 2, 0)
            self.draw_footer(
                [("a", "add"), ("e/Enter", "edit"), ("d", "delete"), ("Esc", "save & back"), ("q", "save & back")],
                local_msg,
            )
            local_msg = ""
            ch = self.scr.getch()
            if ch in (curses.KEY_UP, ord("k")) and rules:
                cursor = (cursor - 1) % len(rules)
            elif ch in (curses.KEY_DOWN, ord("j")) and rules:
                cursor = (cursor + 1) % len(rules)
            elif ch in (ord("a"), ord("A")):
                rule = self._rule_form(None, vmbr_addr, rules, -1)
                if rule is not None:
                    rules.append(rule)
                    cursor = len(rules) - 1
                    self.profile[fid]["forwards"] = rules
                    self.save_state()
                    local_msg = "Rule added."
            elif ch in (ord("e"), ord("E"), 10, 13, curses.KEY_ENTER) and rules:
                rule = self._rule_form(rules[cursor], vmbr_addr, rules, cursor)
                if rule is not None:
                    rules[cursor] = rule
                    self.profile[fid]["forwards"] = rules
                    self.save_state()
                    local_msg = "Rule updated."
            elif ch in (ord("d"), ord("D"), curses.KEY_DC) and rules:
                removed = rules.pop(cursor)
                cursor = max(0, min(cursor, len(rules) - 1))
                self.profile[fid]["forwards"] = rules
                self.save_state()
                local_msg = f"Deleted {removed.get('proto')}/{removed.get('ext_port')} → {removed.get('vm_ip')}:{removed.get('int_port')}."
            elif ch in (27, ord("q"), ord("Q")):
                return [dict(r) for r in rules]
            elif ch == curses.KEY_RESIZE:
                continue

    def _rule_validate(self, rule: Dict[str, Any], vmbr_addr: str,
                       rules: Sequence[Dict[str, Any]], editing_idx: int) -> Optional[str]:
        err = feat.validate_forward(rule, vmbr_addr)
        if err:
            return err
        key = (str(rule.get("proto", "")).lower(), str(rule.get("ext_port", "")))
        for i, other in enumerate(rules):
            if i == editing_idx:
                continue
            if (str(other.get("proto", "")).lower(), str(other.get("ext_port", ""))) == key:
                return f"{key[0].upper()} external port {key[1]} is already used by another rule."
        return None

    def _rule_form(self, existing: Optional[Dict[str, Any]], vmbr_addr: str,
                   rules: Sequence[Dict[str, Any]], editing_idx: int) -> Optional[Dict[str, Any]]:
        rule: Dict[str, Any] = {
            "proto": "tcp", "ext_port": "", "vm_ip": "", "int_port": "", "comment": "",
        }
        if existing:
            rule.update({k: existing.get(k, rule[k]) for k in rule})
        fields: List[Tuple[str, str, str]] = [
            ("proto", "Protocol", "tcp or udp"),
            ("ext_port", "External port", "Port on the laptop's Wi-Fi IP (1–65535)"),
            ("vm_ip", "VM IP address", "Must be a host address inside the vmbr0 subnet"),
            ("int_port", "VM port", "Service port inside the VM (1–65535)"),
            ("comment", "Comment", "Optional label, e.g. web, ssh, minecraft"),
        ]
        idx = 0
        form_msg = ""
        while True:
            self._resize()
            self.draw_header(2, info="port forwarding rule")
            top, bottom = self.content_bounds()
            title = "Edit port forwarding rule" if existing else "Add a port forwarding rule"
            self.put(top, 2, title, self.a_bold)
            form_top = top + 2
            for i, (key, label, _hint) in enumerate(fields):
                y = form_top + i * 2
                val = str(rule.get(key, ""))
                selected = i == idx
                if key == "proto":
                    display = f"< {val.upper()} >  (Enter toggles tcp/udp)"
                elif val:
                    display = val
                else:
                    display = "(empty)"
                if selected:
                    self.fill_row(y, self.a_sel, " ")
                    self.put(y, 2, f"▸ {label}", self.a_sel)
                    self.put(y, 24, display, self.a_sel)
                else:
                    self.put(y, 4, label, self.a_white)
                    self.put(y, 24, display, 0 if val else self.a_dim)
            hint = fields[idx][2]
            self.put(form_top + len(fields) * 2 + 1, 2, hint, self.a_dim)
            err = self._rule_validate(rule, vmbr_addr, rules, editing_idx)
            if err:
                self.put(form_top + len(fields) * 2 + 2, 2, f"Error: {err}", self.a_red)
            status = form_msg
            if not status and err:
                status = err
            self.draw_footer(
                [("↑↓", "field"), ("Enter", "edit/toggle"), ("s", "save rule"), ("Esc", "cancel")],
                status, self.a_red if status and not form_msg else 0,
            )
            form_msg = ""
            ch = self.scr.getch()
            if ch in (curses.KEY_UP, ord("k")):
                idx = (idx - 1) % len(fields)
            elif ch in (curses.KEY_DOWN, ord("j")):
                idx = (idx + 1) % len(fields)
            elif ch in (10, 13, curses.KEY_ENTER, ord(" ")):
                key, label, _hint = fields[idx]
                if key == "proto":
                    rule["proto"] = "udp" if str(rule.get("proto", "tcp")).lower() == "tcp" else "tcp"
                else:
                    new_val = self.prompt_text(label, str(rule.get(key, "")), hint=_hint)
                    if new_val is not None:
                        rule[key] = new_val.strip()
                    self._resize()
            elif ch in (ord("s"), ord("S")):
                err = self._rule_validate(rule, vmbr_addr, rules, editing_idx)
                if err:
                    form_msg = ""
                    self.message("Error: " + err, self.a_red)
                    time.sleep(1)
                else:
                    return dict(rule)
            elif ch == 27:
                return None
            elif ch == curses.KEY_RESIZE:
                continue

    # ------------------------------------------------------------ review screen
    def screen_review(self) -> str:
        msg = self.rev_message
        self.rev_message = ""
        while True:
            self._resize()
            self.draw_header(3, info=f"target {self.rel.id}")
            top, bottom = self.content_bounds()
            errors = feat.validate_selected_profile(self.selected, self.profile)
            self.put(top, 2, "Review the bundle before building", self.a_bold)
            y = top + 2
            self.put(y, 2, "Target", self.a_dim)
            self.put(y, 18, f"{self.rel.name} · {self.rel.debian_name} · {self.rel.arch} · "
                            f"proxmox-ve {self.rel.meta_version}", self.a_white)
            y += 1
            self.put(y, 2, "Features", self.a_dim)
            fnames = [feat.FEATURES_BY_ID[f].title for f in self.selected]
            if fnames:
                flines = wrap_text(", ".join(fnames), max(20, self.w - 22))
                for i, ln in enumerate(flines):
                    self.put(y + i, 18, ln, 0)
                y += max(1, len(flines))
            else:
                self.put(y, 18, "core toolkit only (no optional feature modules)", self.a_dim)
                y += 1
            self.put(y, 18, "Only these features are compiled into the generated script.", self.a_dim)
            y += 2

            # defaults summary
            self.put(y, 2, "Embedded defaults", self.a_accent)
            y += 1
            rows = feat.profile_summary_lines(self.selected, self.profile)
            if not rows:
                self.put(y, 4, "No configurable features selected.", self.a_dim)
                y += 1
            else:
                label_w = min(22, max(14, self.w // 4))
                for k, v in rows:
                    if y >= bottom - 4:
                        self.put(y, 4, "… (full list in the generated README)", self.a_dim)
                        y += 1
                        break
                    self.put(y, 4, k, self.a_dim)
                    vlines = wrap_text(v, max(20, self.w - label_w - 8))
                    for i, ln in enumerate(vlines[:2]):
                        self.put(y + i, 4 + label_w, ln, 0)
                    y += max(1, min(2, len(vlines)))
            y += 1

            self.put(y, 2, "Output directory", self.a_dim)
            self.put(y, 20, str(Path(self.output).expanduser()), self.a_white)
            y += 1
            for ln in wrap_text("Gets proxmox-laptop-setup.sh, README.md, packages/, build-info.json, config-profile.json",
                                max(20, self.w - 24)):
                self.put(y, 20, ln, self.a_dim)
                y += 1
            pkg_hint = "Packages are resolved and downloaded during the build (cached copies are reused)."
            if self.offline:
                pkg_hint = "Offline mode: only cached package indexes/files will be used."
            for ln in wrap_text(pkg_hint, max(20, self.w - 24)):
                self.put(y, 20, ln, self.a_dim)
                y += 1

            status = msg
            status_attr = 0
            if not status and errors:
                first = next(iter(errors))
                status = f"Cannot build yet: {first} — {errors[first]}"
                status_attr = self.a_red
            self.draw_footer(
                [("b/Enter", "build"), ("o", "output dir"), ("Esc", "back"), ("q", "quit")],
                status, status_attr,
            )
            msg = ""
            ch = self.scr.getch()
            if ch in (ord("b"), ord("B"), 10, 13, curses.KEY_ENTER):
                if errors:
                    k = next(iter(errors))
                    msg = f"Fix this first: {k} — {errors[k]}"
                    continue
                outcome = self.screen_build()
                nxt = self.screen_result(outcome)
                if nxt == "quit":
                    return "quit"
            elif ch in (ord("o"), ord("O")):
                new_out = self.prompt_text("Output directory", self.output, hint="Relative to the current directory or absolute")
                if new_out is not None and new_out.strip():
                    self.output = new_out.strip()
                    self.save_state()
            elif ch == 27:
                return "defaults" if self._config_tabs() else "features"
            elif ch == curses.KEY_RESIZE:
                continue
            elif ch in (ord("q"), ord("Q")):
                return "quit"

    # ------------------------------------------------------------- build screen
    def screen_build(self) -> Tuple[str, Any]:
        self._resize()
        req = builder.BuildRequest(
            release=self.rel,
            features=list(self.selected),
            profile=self.profile,
            output_dir=Path(self.output).expanduser(),
            offline=self.offline,
            refresh=False,
            seed_dirs=[APP_ROOT / "packages"] if (APP_ROOT / "packages").is_dir() else [],
            cache_dir=None,
            dry_run=False,
            verify=True,
            catalog_source=self.meta.source,
            catalog_fetched=self.meta.fetched_at,
        )
        q: "queue.Queue[Tuple[str, Any]]" = queue.Queue()
        log: Deque[str] = deque(maxlen=400)
        phases_done: List[str] = []
        phase_status: Dict[str, str] = {p: "pending" for p in PHASES}
        current_phase = "prepare"
        outcome: Optional[Tuple[str, Any]] = None

        def progress(phase: str, message: str, done: int, total: int) -> None:
            q.put(("progress", (phase, message, done, total)))

        def worker() -> None:
            try:
                res = builder.build_bundle(req, progress=progress)
                q.put(("result", res))
            except builder.BuildError as exc:
                q.put(("error", (str(exc), exc.details)))
            except Exception as exc:  # noqa: BLE001
                q.put(("error", (f"Unexpected build error: {exc}", [])))

        th = threading.Thread(target=worker, daemon=True)
        th.start()
        spinner = "⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏"
        tick = 0
        self.scr.timeout(100)
        try:
            while outcome is None:
                try:
                    while True:
                        kind, payload = q.get_nowait()
                        if kind == "progress":
                            phase, message, done, total = payload
                            if phase != current_phase:
                                if current_phase in phase_status and phase_status[current_phase] != "done":
                                    phase_status[current_phase] = "done"
                                    if current_phase not in phases_done:
                                        phases_done.append(current_phase)
                                current_phase = phase
                            phase_status[phase] = "done" if phase == "done" else "active"
                            if done and total:
                                log.append(f"{message}  [{done}/{total}]")
                            else:
                                log.append(message)
                        elif kind == "result":
                            outcome = ("ok", payload)
                        elif kind == "error":
                            outcome = ("error", payload)
                except queue.Empty:
                    pass
                if outcome is None:
                    tick += 1
                    self._draw_build(phase_status, current_phase, log, spinner[tick % len(spinner)])
                    try:
                        ch = self.scr.getch()
                        if ch == curses.KEY_RESIZE:
                            self._resize()
                    except curses.error:
                        pass
        finally:
            self.scr.timeout(-1)
        assert outcome is not None
        if outcome[0] == "ok":
            self.save_state()
        return outcome

    def _draw_build(self, phase_status: Dict[str, str], current_phase: str,
                    log: Deque[str], spin: str) -> None:
        self.draw_header(4, info=f"target {self.rel.id}")
        top, bottom = self.content_bounds()
        self.put(top, 2, f"{spin} Building bundle for {self.rel.name} in {Path(self.output).expanduser()}", self.a_accent)
        y = top + 2
        order = ["prepare", "resolve", "download", "generate", "verify"]
        for p in order:
            st = phase_status.get(p, "pending")
            if p == "indexes" and "indexes" in phase_status:
                st = phase_status["indexes"]
            mark = "✓" if st == "done" else ("●" if p == current_phase or st == "active" else "○")
            attr = self.a_green if st == "done" else (self.a_accent if st == "active" or p == current_phase else self.a_dim)
            self.put(y, 3, f"{mark} {PHASE_LABELS.get(p, p)}", attr)
            y += 1
        y += 1
        self.hline(y - 1, self.a_dim)
        lines = list(log)[-(max(2, bottom - y - 1)):]
        for i, ln in enumerate(lines):
            self.put(y + i, 3, ln, self.a_dim if i < len(lines) - 1 else 0)
        self.draw_footer([], "Resolving and fetching packages — this may take a moment on first run.")

    # ------------------------------------------------------------ result screen
    def screen_result(self, outcome: Tuple[str, Any]) -> str:
        kind, payload = outcome
        self.last_build = outcome
        self._resize()
        if kind == "ok":
            res: builder.BuildResult = payload
            self.rev_message = f"Bundle built in {res.output_dir} — {len(res.records)} package(s), {builder.generator.human_size(res.total_bytes)}."
        else:
            msg, _details = payload
            self.rev_message = f"Build failed: {msg}"
        while True:
            self._resize()
            self.draw_header(4, info="result")
            top, bottom = self.content_bounds()
            if kind == "ok":
                res: builder.BuildResult = payload
                self.put(top, 2, "✔ Bundle ready", self.a_green)
                y = top + 2
                rows = [
                    ("Output", str(res.output_dir)),
                    ("Target", f"{res.release.name} · {res.release.debian_name} · {res.release.arch}"),
                    ("Features", ", ".join(feat.FEATURES_BY_ID[f].title for f in res.features) or "core toolkit only"),
                    ("Packages", f"{len(res.records)} file(s) · {builder.generator.human_size(res.total_bytes)} "
                                 f"({res.downloaded_from_network} downloaded, {len(res.records) - res.downloaded_from_network} cached)"),
                    ("Script", str(res.script_path or "")),
                    ("README", str(res.readme_path or "")),
                    ("Metadata", str(res.build_info_path or "")),
                    ("Verify", f"{res.checksum_message or ''} · {(res.syntax_message or 'syntax not checked')}"),
                    ("Duration", f"{res.duration_seconds:.1f}s"),
                ]
                label_w = 11
                for k, v in rows:
                    if y >= bottom - 5:
                        break
                    self.put(y, 2, k, self.a_dim)
                    for i, ln in enumerate(wrap_text(v, max(20, self.w - label_w - 5))[:2]):
                        self.put(y + i, 2 + label_w, ln, self.a_white if i == 0 else 0)
                    y += 1 if len(wrap_text(v, max(20, self.w - label_w - 5))) <= 1 else 2
                if res.added_features:
                    self.put(y, 2, "Auto-added", self.a_dim)
                    self.put(y, 2 + label_w, ", ".join(feat.FEATURES_BY_ID[f].title for f in res.added_features), self.a_dim)
                    y += 1
                for wmsg in res.warnings[:3]:
                    for ln in wrap_text("Warning: " + wmsg, self.w - 6):
                        if y < bottom - 2:
                            self.put(y, 2, ln, self.a_red)
                            y += 1
                y = max(y + 1, bottom - 3)
                self.put(y, 2, "Next: copy this folder to a USB drive and run on the Proxmox host:", self.a_accent)
                if y + 1 < bottom:
                    self.put(y + 1, 4, "sudo bash proxmox-laptop-setup.sh", self.a_white)
            else:
                msg, details = payload
                self.put(top, 2, "✖ Build failed", self.a_red)
                y = top + 2
                for ln in wrap_text(msg, self.w - 8):
                    self.put(y, 4, ln, self.a_red)
                    y += 1
                y += 1
                for d in details[: max(1, bottom - y - 2)]:
                    for ln in wrap_text("• " + d, self.w - 8, subsequent="  "):
                        if y >= bottom - 1:
                            break
                        self.put(y, 4, ln, 0)
                        y += 1
                self.rev_message = f"Build failed: {msg}"
            self.draw_footer([("Enter", "back to review"), ("q", "quit")])
            ch = self.scr.getch()
            if ch in (10, 13, curses.KEY_ENTER, 27):
                return "review"
            if ch == curses.KEY_RESIZE:
                continue
            if ch in (ord("q"), ord("Q")):
                return "quit"

    # ------------------------------------------------------------------- main
    def main(self) -> int:
        step = "release"
        while step not in ("quit", None):
            try:
                if step == "release":
                    step = self.screen_release()
                elif step == "features":
                    step = self.screen_features()
                elif step == "defaults":
                    step = self.screen_defaults()
                elif step == "review":
                    step = self.screen_review()
                else:
                    step = "release"
            except KeyboardInterrupt:
                step = "quit"
        self.save_state()
        return 0


def run(offline: bool = False, release_override: Optional[str] = None,
        output_override: Optional[str] = None) -> int:
    """Launch the interactive builder. Returns a process exit code."""
    if not (sys.stdout.isatty() and sys.stdin.isatty()):
        print("The interactive builder needs a terminal. Use `pve-laptop-toolkit build` "
              "or `pve-laptop-toolkit list-versions` for non-interactive mode.", file=sys.stderr)
        return 2
    try:
        locale.setlocale(locale.LC_ALL, "")
    except locale.Error:
        pass
    rels, meta = releases.load_catalog(offline=offline)
    if not rels:
        print("No Proxmox VE releases available.", file=sys.stderr)
        return 1
    st = state.load_state()

    def _main(scr: "curses._CursesWindow") -> int:
        app = TUIApp(scr, rels, meta, st, offline, release_override, output_override)
        return app.main()

    try:
        return int(curses.wrapper(_main))
    except KeyboardInterrupt:
        return 130
