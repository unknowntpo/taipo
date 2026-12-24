"""Port of PureDigitAndHomophoneTests.pureDigitVerbatimGuard + bare ASCII / verbatim-first rules."""
import pytest

from taipo_linux import guards


def test_table_has_35_syllables():
    assert len(guards.PURE_DIGIT_SYLLABLES) == 35


@pytest.mark.parametrize("s", ["0912345678", "0911222333", "0988712903", "0919842310", "0987654321",
                               "0912-345-678", "02-2345-6789", "2026", "482910"])
def test_protected(s):
    assert guards.is_protected_digits(s)


@pytest.mark.parametrize("s", ["", "184184", "28604", "284", "184", "56", "54", "g4", "u4", "ji3", "2", "11",
                               "18", "-4", "-3", "-6", "284-4", "193-4", "56-6", "184-4184", "-", "284-"])
def test_not_protected(s):
    assert not guards.is_protected_digits(s)


@pytest.mark.parametrize("s,want", [("rex", True), (" npm ", True), ("你好", False), ("git push", False),
                                    ("a好", False), (" ", True)])
def test_bare_ascii(s, want):
    assert guards.is_bare_single_token_ascii(s) is want


@pytest.mark.parametrize("s,want", [("/catchup", True), ("https://taipo.dev/x", True), ("www.example.com", True),
                                    ("me@example.com", True), ("/4", False), ("su3cl3", False), ("/", False),
                                    ("ji3m/4", False)])
def test_verbatim_first(s, want):
    assert guards.is_verbatim_first(s) is want


def test_short_auto_learnable():
    assert guards.is_short_auto_learnable("su3cl3", "你好")
    assert not guards.is_short_auto_learnable("ji3m/4 npm 5j; wl4ru04", "我用 npm 裝套件")
    assert not guards.is_short_auto_learnable("", "x")


@pytest.mark.parametrize("text", [
    "0912345678", "tel0912345678", "0912-345-678", "02-2345-6789",
    "03-4184841cl3", "04-7234567-1", "04-2234-5678-123", "妳02-2345-6789",
    "03-4184184", "00123456789",  # The code can start in the middle of a digit run.
])
def test_phone_number(text):
    assert guards.has_phone_number(text)


@pytest.mark.parametrize("text", ["184184", "28604", "h264", "03-418484", "0-912345678", "０９１２３４５６７８"])
def test_not_phone_number(text):
    assert not guards.has_phone_number(text)


@pytest.mark.parametrize("keys,want", [
    ("184184", False), ("28604", False), ("ji3184184", False),
    ("h264", False), ("ji3", False), ("ji31234567", True),
    ("tel02-2345", True), ("03-4184184", True), ("2345678", True),
])
def test_number_keys(keys, want):
    assert guards.has_number_keys(keys) is want


@pytest.mark.parametrize("text,want", [
    ("我2345678", True), ("序號-123-", True), ("妳02-2345-6789-1", True),
    ("184184", False), ("2026年", True), ("我有2個", False),
])
def test_protected_digits_in_text(text, want):
    assert guards.has_protected_digits(text) is want


def test_phone_number_does_not_match_zhuyin_lexicon():
    from conftest import lexicon_path

    path = lexicon_path()
    if path is None:
        pytest.skip("zh.tsv not found")
    with path.open(encoding="utf-8") as rows:
        matches = [keys for row in rows if guards.has_phone_number(keys := row.split("\t", 1)[0])]
    assert not matches
