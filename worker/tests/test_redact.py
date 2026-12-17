from meetworker.redact import Redactor, load_secret_words


def test_pattern_data_and_secret_words_are_masked_consistently_and_restored():
    r = Redactor(["PT Sinar Maju", "Proyek Garuda"])
    text = ("Kirim ke budi@sinarmaju.co.id atau WA 0812-3456-7890. NIK 3174012345678901, rekening 123 456 7890. "
            "NPWP 01.234.567.8-901.000, link https://contoh.id/x?token=abc. PT Sinar Maju setuju; pt sinar maju "
            "minta Proyek Garuda selesai Jumat. Hubungi lagi 0812 3456 7890.")
    out = r.redact(text)
    for secret in ("budi@", "0812", "3174012345678901", "123 456 7890", "01.234.567", "contoh.id", "Sinar Maju", "Garuda"):
        assert secret.lower() not in out.lower()
    assert out.count("[TELEPON_1]") == 2 and out.count("[RAHASIA_1]") == 2       # same value, same code
    assert r.counts == {"RAHASIA": 2, "EMAIL": 1, "LINK": 1, "NPWP": 1, "TELEPON": 1, "NOMOR": 2}
    summary = {"summary": ["[RAHASIA_1] setuju harga", "Kontak: [EMAIL_1]"],
               "action_items": [{"title": "Telepon TELEPON_1", "evidence": {"quote": "[RAHASIA_2] selesai Jumat"}}]}
    back = r.restore(summary)
    assert back["summary"] == ["PT Sinar Maju setuju harga", "Kontak: budi@sinarmaju.co.id"]
    assert back["action_items"][0]["title"] == "Telepon 0812-3456-7890"
    assert back["action_items"][0]["evidence"]["quote"] == "Proyek Garuda selesai Jumat"


def test_ordinary_numbers_dates_and_times_stay():
    r = Redactor()
    text = "Rapat 19/10/2026 jam 13.30, target 2.500 user, anggaran Rp 15.000.000, versi 3.2.1, sprint 42."
    assert r.redact(text) == text and r.counts == {}


def test_unknown_codes_are_left_alone():
    assert Redactor().restore("lihat [EMAIL_9]") == "lihat [EMAIL_9]"


def test_secret_words_file_is_created_with_instructions_and_read_longest_first(tmp_path):
    assert load_secret_words(tmp_path) == [] and (tmp_path / "secret-words.txt").exists()
    (tmp_path / "secret-words.txt").write_text("# komentar\nSinar\nPT Sinar Maju\n\n")
    assert load_secret_words(tmp_path) == ["PT Sinar Maju", "Sinar"]
