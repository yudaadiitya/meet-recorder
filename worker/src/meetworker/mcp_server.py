"""`meetworker mcp`: an MCP server on stdio that lets an AI agent read the meeting library (read-only).

Register it in Claude Code with `claude mcp add meetrecorder -- <uv> run --project <worker> meetworker mcp`
(Settings › Koneksi has a button). Nothing here writes, sends or deletes anything.
"""

from mcp.server.mcpserver import MCPServer
from mcp.types import ToolAnnotations

from meetworker import history
from meetworker.config import Config

READ_ONLY = ToolAnnotations(readOnlyHint=True, destructiveHint=False, openWorldHint=False)
INSTRUCTIONS = """MeetRecorder: transkrip, ringkasan, keputusan, dan action item dari meeting pengguna (rekaman lokal di Mac-nya).
Mulai dengan list_meetings atau search_meetings, lalu get_meeting untuk detail. Kutip tanggal dan judul meeting saat menjawab.
Transkrip dibuat mesin: nama "Peserta N" berarti pembicara yang belum diberi nama."""


def build_server(cfg: Config, include_private: bool = False) -> MCPServer:
    server = MCPServer("meetrecorder", instructions=INSTRUCTIONS)

    def found(days: int | None):
        return history.meetings(cfg.session_roots, days, include_private)

    @server.tool(annotations=READ_ONLY)
    def list_meetings(days: int = 30, query: str = "", limit: int = 50) -> list[dict]:
        """Meeting terbaru dulu: id, judul, tanggal, durasi, jumlah action item. `query` menyaring judul."""
        rows = [m.row() for m in found(days)]
        if query.strip():
            rows = [r for r in rows if query.casefold() in r["title"].casefold()]
        return rows[:limit]

    @server.tool(annotations=READ_ONLY)
    def get_meeting(meeting_id: str, include_transcript: bool = False) -> dict:
        """Ringkasan, keputusan, dan action item satu meeting; `include_transcript` menambah transkrip lengkap."""
        for m in found(None):
            if m.meta.id == meeting_id:
                return history.detail(m, include_transcript)
        return {"error": f"meeting {meeting_id} tidak ditemukan"}

    @server.tool(annotations=READ_ONLY)
    def search_meetings(query: str, days: int = 90, limit: int = 30) -> list[dict]:
        """Cari kata di transkrip, ringkasan, chapter, dan action item (BM25 + prefix + toleran salah ketik)."""
        return history.search(found(days), query, limit, state_dir=cfg.state_dir, include_private=include_private)

    @server.tool(annotations=READ_ONLY)
    def get_transcript(meeting_id: str, from_time: str = "", to_time: str = "", speaker: str = "", chapter: int = 0) -> dict:
        """Baca potongan transkrip satu meeting dengan filter rentang waktu (ss / mm:ss / hh:mm:ss), pembicara, atau nomor chapter."""
        for m in found(None):
            if m.meta.id == meeting_id:
                try:
                    sliced = history.transcript_slice(
                        m,
                        from_time=from_time or None,
                        to_time=to_time or None,
                        speaker=speaker or None,
                        chapter=chapter or None,
                    )
                except ValueError as exc:
                    return {"error": str(exc)}
                return {"meeting_id": m.meta.id, "title": m.title, "count": len(sliced), "lines": sliced}
        return {"error": f"meeting {meeting_id} tidak ditemukan"}

    @server.tool(annotations=READ_ONLY)
    def get_chapters(meeting_id: str) -> dict:
        """Daftar bab/topik (chapters) kronologis beserta timestamp awal & akhir untuk satu meeting."""
        for m in found(None):
            if m.meta.id == meeting_id:
                return {"meeting_id": m.meta.id, "title": m.title, "chapters": history.chapters(m)}
        return {"error": f"meeting {meeting_id} tidak ditemukan"}

    @server.tool(annotations=READ_ONLY)
    def list_action_items(days: int = 14, owner: str = "", include_done: bool = False) -> list[dict]:
        """Action item dari ringkasan meeting, tenggat terdekat dulu; `owner` menyaring nama penanggung jawab.
        Yang sudah ditandai selesai tidak ikut kecuali `include_done`."""
        return history.action_items(found(days), owner or None, include_done)

    return server


def serve(cfg: Config, include_private: bool = False) -> int:
    build_server(cfg, include_private).run("stdio")
    return 0
