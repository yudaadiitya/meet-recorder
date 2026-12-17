"""Incremental SQLite FTS5 search index (`<state_dir>/search.sqlite`) with BM25 ranking and fuzzy fallback.

Indexes meeting titles, summary points, decisions, action items, chapters, and transcript lines (with user
annotations applied). Respects the two privacy invariants:
- Lines marked `off_record` are never indexed or returned.
- Sessions with `visibility == "privat"` are tracked per-session and excluded unless `include_private=True`.
"""

from __future__ import annotations

import difflib
import os
import re
import sqlite3
from pathlib import Path
from typing import Iterable

from meetworker.annotations import apply, is_off_record, load_annotations
from meetworker.transcript import fmt_ts, load_segments

INDEX_FILENAME = "search.sqlite"
SCHEMA_VERSION = 1
_WATCHED_FILES = ("meta.json", "transcript.json", "summary.json", "annotations.json")
_TOKEN_RE = re.compile(r"[^\W_]+", re.UNICODE)


def tokenize(text: str) -> list[str]:
    """Extract lowercase word tokens compatible with SQLite FTS5 `unicode61`."""
    return [m.group(0) for m in _TOKEN_RE.finditer(text.casefold()) if m.group(0)]


def session_fingerprint(session_dir: Path) -> str:
    """Fast stat-only fingerprint across the session's metadata, transcript, summary, and annotations."""
    parts = [str(session_dir)]
    for name in _WATCHED_FILES:
        try:
            st = (session_dir / name).stat()
            parts.append(f"{st.st_mtime_ns}:{st.st_size}")
        except OSError:
            parts.append("-")
    return "|".join(parts)


def _session_exists(session_dir: Path) -> bool:
    if not (session_dir / "transcript.json").is_file() or not (session_dir / "meta.json").is_file():
        return False
    return True


def _levenshtein(a: str, b: str) -> int:
    if a == b:
        return 0
    if len(a) < len(b):
        a, b = b, a
    if not b:
        return len(a)
    prev = list(range(len(b) + 1))
    for i, ca in enumerate(a, 1):
        curr = [i]
        for j, cb in enumerate(b, 1):
            curr.append(min(prev[j] + 1, curr[j - 1] + 1, prev[j - 1] + (ca != cb)))
        prev = curr
    return prev[-1]


def _fuzzy_candidates(token: str, vocab: list[tuple[str, int]], limit: int = 3) -> list[str]:
    """Find close indexed vocabulary terms for typo / Whisper mis-hearing fallback."""
    n = len(token)
    if n < 4:
        return []
    max_dist = 1 if n <= 5 else 2
    scored: list[tuple[int, float, int, str]] = []
    for term, freq in vocab:
        if term == token or abs(len(term) - n) > max_dist:
            continue
        if max_dist == 2 and term[0] != token[0] and _levenshtein(token[:2], term[:2]) > 1:
            continue
        dist = _levenshtein(token, term)
        if dist > max_dist:
            continue
        ratio = difflib.SequenceMatcher(None, token, term).ratio()
        if dist == 2 and (term[0] != token[0] or ratio < 0.78):
            continue
        if dist == 1 and ratio < 0.65:
            continue
        scored.append((dist, -ratio, -freq, term))
    scored.sort()
    return [term for _, _, _, term in scored[:limit]]


def _fts_term(term: str, prefix: bool = True) -> str:
    safe = term.replace('"', "")
    return f'"{safe}"*' if prefix else f'"{safe}"'


def _fts_clause(terms: list[str], prefix: bool = True) -> str:
    parts = [_fts_term(t, prefix=prefix) for t in terms if t]
    if not parts:
        return ""
    if len(parts) == 1:
        return parts[0]
    return "(" + " OR ".join(parts) + ")"


class SearchIndex:
    """SQLite FTS5 index at `<state_dir>/search.sqlite` (or `:memory:`)."""

    def __init__(self, db_path: Path | str):
        self._memory = db_path == ":memory:"
        if not self._memory:
            path = Path(db_path)
            path.parent.mkdir(parents=True, exist_ok=True)
            self._db = sqlite3.connect(path, timeout=5.0)
        else:
            self._db = sqlite3.connect(":memory:")
        self._ensure_schema()

    def _ensure_schema(self) -> None:
        if not self._memory:
            self._db.execute("PRAGMA journal_mode=WAL")
            self._db.execute("PRAGMA synchronous=NORMAL")
        version = self._db.execute("PRAGMA user_version").fetchone()[0]
        if version != SCHEMA_VERSION:
            self._db.executescript(
                """
                DROP TRIGGER IF EXISTS items_ai;
                DROP TRIGGER IF EXISTS items_ad;
                DROP TABLE IF EXISTS items_vocab;
                DROP TABLE IF EXISTS items_fts;
                DROP TABLE IF EXISTS items;
                DROP TABLE IF EXISTS sessions;
                """
            )
            self._db.executescript(
                f"""
                CREATE TABLE sessions (
                    session_id TEXT PRIMARY KEY,
                    session_dir TEXT NOT NULL,
                    fingerprint TEXT NOT NULL,
                    title TEXT NOT NULL,
                    started_at TEXT NOT NULL,
                    date TEXT NOT NULL,
                    visibility TEXT
                );
                CREATE TABLE items (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    session_id TEXT NOT NULL,
                    kind TEXT NOT NULL,
                    at TEXT,
                    speaker TEXT,
                    owner TEXT,
                    display_text TEXT NOT NULL,
                    title_text TEXT NOT NULL,
                    body_text TEXT NOT NULL,
                    speaker_text TEXT NOT NULL
                );
                CREATE INDEX idx_items_session ON items(session_id);
                CREATE VIRTUAL TABLE items_fts USING fts5(
                    title_text,
                    body_text,
                    speaker_text,
                    content='items',
                    content_rowid='id',
                    tokenize='unicode61 remove_diacritics 2'
                );
                CREATE TRIGGER items_ai AFTER INSERT ON items BEGIN
                    INSERT INTO items_fts(rowid, title_text, body_text, speaker_text)
                    VALUES (new.id, new.title_text, new.body_text, new.speaker_text);
                END;
                CREATE TRIGGER items_ad AFTER DELETE ON items BEGIN
                    INSERT INTO items_fts(items_fts, rowid, title_text, body_text, speaker_text)
                    VALUES ('delete', old.id, old.title_text, old.body_text, old.speaker_text);
                END;
                CREATE VIRTUAL TABLE items_vocab USING fts5vocab(items_fts, row);
                PRAGMA user_version = {SCHEMA_VERSION};
                """
            )
            self._db.commit()

    def close(self) -> None:
        self._db.close()

    def __enter__(self) -> SearchIndex:
        return self

    def __exit__(self, *exc) -> None:
        self.close()

    def _delete_session(self, session_id: str) -> None:
        self._db.execute("DELETE FROM items WHERE session_id = ?", (session_id,))
        self._db.execute("DELETE FROM sessions WHERE session_id = ?", (session_id,))

    def _index_meeting(self, meeting) -> None:
        sid = meeting.meta.id
        self._delete_session(sid)
        self._db.execute(
            """INSERT INTO sessions (session_id, session_dir, fingerprint, title, started_at, date, visibility)
               VALUES (?, ?, ?, ?, ?, ?, ?)""",
            (
                sid,
                str(meeting.dir),
                session_fingerprint(meeting.dir),
                meeting.title,
                meeting.meta.started_at.isoformat(),
                meeting.meta.started_at.astimezone().date().isoformat(),
                meeting.meta.visibility,
            ),
        )
        rows: list[tuple[str, str, str | None, str | None, str | None, str, str, str, str]] = [
            (sid, "judul", None, None, None, meeting.title, meeting.title, "", ""),
        ]
        summary = meeting.summary if meeting.summary and meeting.summary.get("status") == "ok" else {}
        for point in (summary.get("summary") or []) + (summary.get("decisions") or []):
            if isinstance(point, str) and point.strip():
                rows.append((sid, "ringkasan", None, None, None, point, "", point, ""))
        for item in summary.get("action_items") or []:
            if not isinstance(item, dict) or not item.get("include", True):
                continue
            item_title = str(item.get("title") or "")
            item_desc = str(item.get("description") or "")
            owner = item.get("mentioned_owner")
            body = " ".join(p for p in (item_desc, str(owner or "")) if p).strip()
            if item_title or body:
                rows.append((sid, "action item", None, None, owner, item_title, item_title, body, ""))
        for ch in summary.get("chapters") or []:
            if not isinstance(ch, dict):
                continue
            ch_title = str(ch.get("title") or "").strip()
            ch_summary = str(ch.get("summary") or "").strip()
            ch_start = str(ch.get("start") or "").strip() or None
            display = f"{ch_title}: {ch_summary}" if ch_title and ch_summary else (ch_title or ch_summary)
            if display:
                rows.append((sid, "chapter", ch_start, None, None, display, ch_title, ch_summary, ""))

        annotations = load_annotations(meeting.dir)
        raw = load_segments(meeting.dir / "transcript.json")
        for seg, original in zip(apply(raw, annotations), raw):
            if is_off_record(original, annotations.off_record):
                continue
            rows.append((sid, "transkrip", fmt_ts(seg.start), seg.speaker, None, seg.text, "", seg.text, seg.speaker))

        self._db.executemany(
            """INSERT INTO items
               (session_id, kind, at, speaker, owner, display_text, title_text, body_text, speaker_text)
               VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)""",
            rows,
        )

    def sync(self, meetings_list: Iterable[object], prune: bool = True) -> dict[str, int]:
        """Incrementally sync index with `meetings_list`. Unchanged sessions are skipped by stat fingerprint."""
        existing = {
            row[0]: (row[1], row[2])
            for row in self._db.execute("SELECT session_id, fingerprint, session_dir FROM sessions").fetchall()
        }
        seen_ids: set[str] = set()
        indexed = 0
        skipped = 0
        pruned = 0

        for meeting in meetings_list:
            sid = meeting.meta.id
            seen_ids.add(sid)
            fp = session_fingerprint(meeting.dir)
            if existing.get(sid) == (fp, str(meeting.dir)):
                skipped += 1
                continue
            self._index_meeting(meeting)
            indexed += 1

        if prune:
            for sid, (_, sdir) in existing.items():
                if sid in seen_ids:
                    continue
                path = Path(sdir)
                # Keep sessions on an unmounted external drive; remove sessions whose files were deleted.
                if path.parent.exists() and not _session_exists(path):
                    self._delete_session(sid)
                    pruned += 1

        if indexed or pruned:
            self._db.commit()
        return {"indexed": indexed, "skipped": skipped, "pruned": pruned}

    def _in_clause(self, col: str, values: list[str], temp_table: str) -> tuple[str, list]:
        if len(values) <= 400:
            placeholders = ",".join("?" for _ in values)
            return f"{col} IN ({placeholders})", list(values)
        self._db.execute(f"CREATE TEMP TABLE IF NOT EXISTS {temp_table} (session_id TEXT PRIMARY KEY)")
        self._db.execute(f"DELETE FROM {temp_table}")
        self._db.executemany(
            f"INSERT OR IGNORE INTO {temp_table} (session_id) VALUES (?)",
            [(v,) for v in values],
        )
        return f"{col} IN (SELECT session_id FROM {temp_table})", []

    def _allowed_filter(self, session_ids: list[str] | None, include_private: bool) -> tuple[str, list]:
        clauses: list[str] = []
        params: list = []
        if not include_private:
            clauses.append("(s.visibility IS NULL OR s.visibility != 'privat')")
        if session_ids is not None:
            in_sql, in_params = self._in_clause("s.session_id", session_ids, "_allowed_sessions")
            clauses.append(in_sql)
            params.extend(in_params)
        return (" AND ".join(clauses) if clauses else "1=1"), params

    def _run_clauses(
        self,
        clauses: list[str],
        where_sql: str,
        where_params: list,
        limit: int,
    ) -> list[dict]:
        if not clauses or limit <= 0:
            return []
        hits: list[dict] = []
        seen_item_ids: set[int] = set()

        # 1. Exact/prefix match where all query clauses match the same item, ranked by BM25.
        all_match = " AND ".join(clauses)
        rows = self._db.execute(
            f"""SELECT i.id, s.session_id, s.title, s.date, i.kind, i.at, i.speaker, i.owner, i.display_text
                FROM items_fts
                JOIN items i ON i.id = items_fts.rowid
                JOIN sessions s ON s.session_id = i.session_id
                WHERE items_fts MATCH ? AND ({where_sql})
                ORDER BY bm25(items_fts, 3.0, 1.0, 1.2) ASC, s.started_at DESC, i.id ASC
                LIMIT ?""",
            [all_match, *where_params, limit],
        ).fetchall()
        for item_id, sid, title, date, kind, at, speaker, owner, text in rows:
            seen_item_ids.add(item_id)
            hits.append(_format_hit(sid, title, date, kind, at, speaker, owner, text))

        # 2. Multi-word match across different items of the same meeting (e.g. title + transcript line).
        if len(clauses) > 1 and len(hits) < limit:
            matching_sessions: set[str] | None = None
            for clause in clauses:
                sids = {
                    row[0]
                    for row in self._db.execute(
                        f"""SELECT DISTINCT i.session_id
                            FROM items_fts
                            JOIN items i ON i.id = items_fts.rowid
                            JOIN sessions s ON s.session_id = i.session_id
                            WHERE items_fts MATCH ? AND ({where_sql})""",
                        [clause, *where_params],
                    ).fetchall()
                }
                matching_sessions = sids if matching_sessions is None else (matching_sessions & sids)
                if not matching_sessions:
                    break
            if matching_sessions:
                sid_list = sorted(matching_sessions)
                sid_sql, sid_params = self._in_clause("s.session_id", sid_list, "_matched_sessions")
                any_match = " OR ".join(clauses)
                rows = self._db.execute(
                    f"""SELECT i.id, s.session_id, s.title, s.date, i.kind, i.at, i.speaker, i.owner, i.display_text
                        FROM items_fts
                        JOIN items i ON i.id = items_fts.rowid
                        JOIN sessions s ON s.session_id = i.session_id
                        WHERE items_fts MATCH ? AND ({where_sql}) AND {sid_sql}
                        ORDER BY bm25(items_fts, 3.0, 1.0, 1.2) ASC, s.started_at DESC, i.id ASC
                        LIMIT ?""",
                    [any_match, *where_params, *sid_params, limit * 2],
                ).fetchall()
                for item_id, sid, title, date, kind, at, speaker, owner, text in rows:
                    if item_id in seen_item_ids:
                        continue
                    seen_item_ids.add(item_id)
                    hits.append(_format_hit(sid, title, date, kind, at, speaker, owner, text))
                    if len(hits) >= limit:
                        break
        return hits[:limit]

    def search(
        self,
        query: str,
        session_ids: list[str] | None = None,
        include_private: bool = False,
        limit: int = 30,
    ) -> list[dict]:
        """BM25-ranked prefix search with typo/fuzzy fallback when exact/prefix yields no results."""
        tokens = tokenize(query)
        if not tokens or limit <= 0:
            return []
        if session_ids is not None and not session_ids:
            return []
        where_sql, where_params = self._allowed_filter(session_ids, include_private)

        # Tier 1 + 2: Exact / prefix matching.
        exact_clauses = [_fts_clause([t], prefix=True) for t in tokens]
        hits = self._run_clauses(exact_clauses, where_sql, where_params, limit)
        if hits:
            return hits

        # Tier 3: Lightweight fuzzy expansion against indexed vocabulary for typos / Whisper mis-hearings.
        vocab = self._db.execute("SELECT term, doc FROM items_vocab").fetchall()
        expanded_clauses: list[str] = []
        changed = False
        for t in tokens:
            has_exact = bool(
                self._db.execute(
                    f"""SELECT 1 FROM items_fts
                        JOIN items i ON i.id = items_fts.rowid
                        JOIN sessions s ON s.session_id = i.session_id
                        WHERE items_fts MATCH ? AND ({where_sql})
                        LIMIT 1""",
                    [_fts_term(t, prefix=True), *where_params],
                ).fetchone()
            )
            if has_exact:
                expanded_clauses.append(_fts_term(t, prefix=True))
                continue
            raw_candidates = _fuzzy_candidates(t, vocab, limit=15)
            candidates: list[str] = []
            for cand in raw_candidates:
                if self._db.execute(
                    f"""SELECT 1 FROM items_fts
                        JOIN items i ON i.id = items_fts.rowid
                        JOIN sessions s ON s.session_id = i.session_id
                        WHERE items_fts MATCH ? AND ({where_sql})
                        LIMIT 1""",
                    [_fts_term(cand, prefix=False), *where_params],
                ).fetchone():
                    candidates.append(cand)
                    if len(candidates) >= 3:
                        break
            if not candidates:
                return []
            changed = True
            expanded_clauses.append(_fts_clause(candidates, prefix=False))

        if not changed:
            return []
        return self._run_clauses(expanded_clauses, where_sql, where_params, limit)


def _format_hit(
    session_id: str,
    title: str,
    date: str,
    kind: str,
    at: str | None,
    speaker: str | None,
    owner: str | None,
    text: str,
) -> dict:
    hit: dict = {"meeting_id": session_id, "title": title, "date": date, "where": kind, "text": text}
    if kind == "action item":
        hit["owner"] = owner
    elif kind == "transkrip":
        hit["at"] = at
        hit["speaker"] = speaker
    elif kind == "chapter" and at:
        hit["at"] = at
    return hit


def open_search_index(state_dir: Path | None) -> SearchIndex:
    """Open `<state_dir>/search.sqlite`, or an in-memory index when `state_dir` is None."""
    if state_dir is None:
        return SearchIndex(":memory:")
    return SearchIndex(state_dir / INDEX_FILENAME)


def is_writable_db(path: Path) -> bool:
    return path.parent.exists() and os.access(path.parent, os.W_OK)
