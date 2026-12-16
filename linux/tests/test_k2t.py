"""Python port of TaipoKey2Text: filters (no model) + golden parity vs Mac CoreML v4.2 (model)."""
import json
from pathlib import Path

from conftest import ROOT, model_dir
from taipo_linux import k2t

GOLDEN = ROOT / "tests" / "fixtures" / "k2t_golden_v42.json"


class TestFilters:
    def test_restore_ascii_spaces_kb(self):  # Spec 046 table rows
        assert k2t.output_filter("consumergroup依然卡在", "consumer group u b06d83y94") == "consumer group依然卡在"
        assert k2t.output_filter("KafkaStreams你", "kafka streams su3") == "Kafka Streams你"

    def test_identifiers_untouched(self):
        assert k2t.restore_ascii_spaces("Key2Text", "key2text su3") == "Key2Text"

    def test_collapse_inter_cjk(self):  # Item #188
        assert k2t.collapse_inter_cjk_spaces("我 覺得") == "我覺得"
        assert k2t.collapse_inter_cjk_spaces("我用 npm 裝套件") == "我用 npm 裝套件"

    def test_list_marker(self):
        assert k2t.output_filter("- 測試", "hk4g4") == "測試"
        assert k2t.output_filter("- 測試", "- hk4g4") == "- 測試"

    def test_strip_tone_spaces(self):
        for a, b in [("g;4 rate", "g;4rate"), ("2k7 memory", "2k7memory"), ("j06 conflict", "j06conflict"),
                     ("v4 test", "v4 test"), ("HTTP 404", "HTTP 404"), ("mp3 player", "mp3 player"),
                     ("2026 100", "2026 100")]:
            assert k2t.strip_redundant_tone_spaces(a) == b, a

    def test_tone1_exclusion(self):
        for w in ("su", "wo", "ji", "go", "to", "up"):
            assert k2t._tone1_syllable(w), w
        for w in ("npm", "bug", "kafka", "group"):
            assert not k2t._tone1_syllable(w), w

    def test_rerank(self):
        r = k2t.rerank_by_keystroke_coverage([("我用裝套件", -0.1), ("我用 npm 裝套件", -0.5)], "ji3m/4 npm 5j; wl4ru04")
        assert r[0][0] == "我用 npm 裝套件"


def test_tokenizer_mac_domain(k2t_model):
    ids = k2t.KeyTokenizer(model_dir() / "key_tokenizer.json").encode("su3", "mac")
    assert ids[:2] == [1, 100] and ids[-1] == 2 and len(ids) == 6


def test_golden_greedy_top1(k2t_model):
    """Top-1 vs Mac `taipo-key2text convert --domain mac` (CoreML). Gate: <= 2 mismatches."""
    gold = json.loads(GOLDEN.read_text(encoding="utf-8"))
    bad = [k for k, g in gold.items() if k2t_model.convert(k) != g["b1"]]
    assert len(bad) <= 2, bad


def test_golden_beam4_top1(k2t_model):
    gold = json.loads(GOLDEN.read_text(encoding="utf-8"))
    bad = [k for k, g in gold.items() if [c.text for c in k2t_model.convert_topk(k, 4)][:1] != g["b4"][:1]]
    assert len(bad) <= 2, bad


def test_public_sim_commits(k2t_model):  # model-level expectations from macos-threads-regression.json
    for keys, want in [("su3cl3", "你好"), ("184184", "爸爸"), ("28604", "答案"), ("youtube", "youtube"),
                       ("/catchup", "/catchup"), ("6.3", "6.3"), ("git push origin main", "git push origin main")]:
        assert k2t_model.convert(keys) == want, keys
