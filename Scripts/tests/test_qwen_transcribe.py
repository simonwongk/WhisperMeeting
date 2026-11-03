#!/usr/bin/env python3
"""Unit tests for the pure logic in Scripts/qwen_transcribe.py.

Run: python3 Scripts/tests/test_qwen_transcribe.py

These import only the helper's pure functions (no mlx / mlx_audio), which live at module scope; the
heavy model imports are deferred inside main(), so importing the module here is safe.
"""

import importlib.util
import json
import os
import sys
import tempfile
import unittest
from types import ModuleType, SimpleNamespace

_SCRIPT = os.path.join(os.path.dirname(__file__), "..", "qwen_transcribe.py")
_spec = importlib.util.spec_from_file_location("qwen_transcribe", _SCRIPT)
qwen = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(qwen)


class DetectedLanguageCodeTests(unittest.TestCase):
    """F41 — the top-level language label must reflect the majority script, not any CJK char."""

    def test_mostly_english_with_one_cjk_name_is_en(self):
        self.assertEqual(qwen.detected_language_code("Let's meet in 北京 next week"), "en")

    def test_mostly_chinese_is_zh(self):
        self.assertEqual(qwen.detected_language_code("我们讨论了太极拳的历史和哲学"), "zh")

    def test_pure_english_is_en(self):
        self.assertEqual(qwen.detected_language_code("hello world"), "en")

    def test_empty_is_en(self):
        self.assertEqual(qwen.detected_language_code("   "), "en")

    # F296 — measured on the committed bench clips by F293's meeting row, which labelled all three
    # of the following `en`. They are Chinese sentences containing ordinary English tech vocabulary,
    # and counting *characters* hands the decision to English because Chinese is dense per
    # character: one Latin loanword outweighs several Chinese words. `cs1` lands on exactly 0.50 of
    # non-whitespace characters, which a strict-majority rule excludes.
    #
    # It matters past the label. `QwenASRClient.swift:171` stores it as the meeting's
    # `languageCode`, and `ClaudeSummarizer.systemPrompt` appends "The transcript's detected
    # language code is …", so a Mandarin meeting would be summarized under an English hint.

    def test_a_code_switched_mandarin_sentence_is_zh(self):
        self.assertEqual(qwen.detected_language_code("我们的 deadline 是这个星期五。"), "zh")
        self.assertEqual(qwen.detected_language_code("帮我 schedule 一个 meeting，明天下午。"), "zh")
        self.assertEqual(qwen.detected_language_code("这个 bug 已经 fix 了，可以 merge 了。"), "zh")

    def test_an_english_sentence_with_two_chinese_names_stays_en(self):
        """The case the old rule existed to protect, which a naive fix would break — trading one
        error for its mirror image. Two names rather than one, because one is the easy version."""
        self.assertEqual(
            qwen.detected_language_code("Let's meet in 北京 and then 上海 next week"), "en"
        )
        self.assertEqual(
            qwen.detected_language_code("The 太极 workshop runs on Tuesday in the main hall"), "en"
        )

    def test_one_loanword_does_not_decide_a_short_chinese_sentence(self):
        self.assertEqual(qwen.detected_language_code("请 review 一下"), "zh")


class AlignmentLanguageTests(unittest.TestCase):
    """F155 — the per-chunk forced-aligner language must follow the MAJORITY script, not any single
    CJK char, so an English-dominant chunk that mentions one Chinese name/term aligns with the English
    model (better word timings) instead of being forced through Chinese alignment."""

    def test_english_dominant_single_cjk_is_english(self):
        self.assertEqual(qwen.alignment_language("Let's meet in 北京 next week", "auto"), "English")

    def test_mostly_chinese_is_chinese(self):
        self.assertEqual(qwen.alignment_language("我们讨论了太极拳的历史和哲学", "auto"), "Chinese")

    def test_pure_english_is_english(self):
        self.assertEqual(qwen.alignment_language("hello world", "auto"), "English")

    def test_empty_text_is_english(self):
        self.assertEqual(qwen.alignment_language("   ", "auto"), "English")

    def test_the_aligner_shares_the_token_rule(self):
        """F296/F155 — both decide by the same rule on purpose, so fixing one and not the other
        would leave the per-chunk aligner disagreeing with the transcript's own label."""
        self.assertEqual(qwen.alignment_language("我们的 deadline 是这个星期五。", "auto"), "Chinese")
        self.assertEqual(
            qwen.alignment_language("Let's meet in 北京 and then 上海 next week", "auto"), "English"
        )

    def test_explicit_request_overrides_text(self):
        # An explicit language request is honored regardless of the chunk's script mix.
        self.assertEqual(qwen.alignment_language("hello world", "Chinese"), "Chinese")
        self.assertEqual(qwen.alignment_language("我们讨论了历史", "English"), "English")


class PinnedLatinLanguageTests(unittest.TestCase):
    """F1099 — German, French and Italian can be pinned. The installed model and forced aligner both list
    all three in `support_languages`; the helper used to honour only English and Chinese, so a pinned
    German meeting was aligned as English and stored as `en`."""

    def test_the_aligner_is_given_the_pinned_language(self):
        for name in ("German", "French", "Italian"):
            self.assertEqual(qwen.alignment_language("Guten Morgen zusammen", name), name)

    def test_a_pin_still_wins_over_the_text_script(self):
        # As for English and Chinese: an explicit request is honoured regardless of the chunk's script.
        self.assertEqual(qwen.alignment_language("我们讨论了历史", "German"), "German")

    def test_an_unknown_request_falls_back_to_the_script_rule(self):
        # Never hand the aligner a name it does not list; the script rule is the safe answer.
        self.assertEqual(qwen.alignment_language("hello world", "Klingon"), "English")
        self.assertEqual(qwen.alignment_language("我们讨论了历史", "Klingon"), "Chinese")

    def test_a_pinned_language_is_stored_as_its_code(self):
        cases = {"English": "en", "Chinese": "zh", "German": "de", "French": "fr", "Italian": "it"}
        for name, code in cases.items():
            self.assertEqual(qwen.result_language_code(name, "Guten Morgen zusammen"), code)

    def test_automatic_still_labels_by_script(self):
        self.assertEqual(qwen.result_language_code("auto", "我们讨论了太极拳的历史和哲学"), "zh")
        self.assertEqual(qwen.result_language_code("auto", "hello world"), "en")

    def test_an_unknown_request_is_not_labelled(self):
        self.assertIsNone(qwen.result_language_code("Klingon", "hello world"))


class AutomaticLatinLanguageTests(unittest.TestCase):
    """F1099 — under Automatic, a German, French or Italian transcript was labelled `en`: mlx-audio 0.3.1
    has no language detection, and the script rule only tells Han from not-Han. Measured on synthetic
    clips: the text itself came back in the right language (German, French and Italian identical or
    one comma apart from the pinned run), only the label was wrong — and the label is what the
    summary prompt is told the transcript's language is."""

    GERMAN = ("Guten Morgen zusammen, danke, dass ihr dabei seid. Fangen wir mit den Quartalszahlen an. "
              "Der Umsatz ist im Vergleich zum letzten Quartal um 12% gestiegen.")
    FRENCH = ("Bonjour à tous, merci d'être là. Commençons par les chiffres du trimestre. Les ventes ont "
              "augmenté de 12% par rapport au trimestre dernier, et nous attendons une décision.")
    ITALIAN = ("Buongiorno a tutti, grazie per essere qui. Cominciamo con i numeri del trimestre. Le "
               "vendite sono cresciute del 12% rispetto al trimestre scorso, e abbiamo anche bisogno di aiuto.")
    ENGLISH = ("Good morning everyone, thanks for joining. Let's start with the quarterly numbers. Sales "
               "grew by 12% compared to last quarter, and we expect a decision by Friday.")

    def test_a_latin_transcript_is_labelled_with_its_language(self):
        self.assertEqual(qwen.result_language_code("auto", self.GERMAN), "de")
        self.assertEqual(qwen.result_language_code("auto", self.FRENCH), "fr")
        self.assertEqual(qwen.result_language_code("auto", self.ITALIAN), "it")
        self.assertEqual(qwen.result_language_code("auto", self.ENGLISH), "en")

    def test_too_little_to_tell_stays_en(self):
        # The label every Latin-script transcript had before: a guess is not better than it.
        self.assertEqual(qwen.result_language_code("auto", "Okay."), "en")
        self.assertEqual(qwen.result_language_code("auto", "Danke"), "en")
        self.assertEqual(qwen.result_language_code("auto", ""), "en")

    def test_a_language_the_app_does_not_offer_stays_en(self):
        self.assertEqual(qwen.result_language_code("auto", "Buenos días a todos, gracias por venir hoy."), "en")

    def test_an_english_meeting_that_quotes_some_german_is_english(self):
        text = self.ENGLISH + " The German team wrote: Der Umsatz ist gestiegen."
        self.assertEqual(qwen.result_language_code("auto", text), "en")

    def test_a_mandarin_transcript_is_still_zh(self):
        self.assertEqual(qwen.result_language_code("auto", "我们的 deadline 是这个星期五。"), "zh")

    def test_the_script_label_is_unchanged(self):
        # `detected_language_code` is the Han/not-Han rule the Swift side mirrors token for token
        # (F468); the language refinement sits on top of it and leaves it alone.
        self.assertEqual(qwen.detected_language_code(self.GERMAN), "en")


class BuildChunksTests(unittest.TestCase):
    """F51 — segment extraction must degrade to [] + warning on schema drift, never raise."""

    def test_valid_segments_build_chunks(self):
        segments = [
            {"text": "hello", "start": 0.0, "end": 1.0},
            {"text": "  ", "start": 1.0, "end": 2.0},  # blank → dropped
        ]
        chunks, warning = qwen.build_chunks(segments)
        self.assertIsNone(warning)
        self.assertEqual(chunks, [{"text": "hello", "start": 0.0, "end": 1.0}])

    def test_schema_drift_degrades_to_warning(self):
        # A changed segment shape (missing the expected "text" key) raises KeyError; the helper must
        # swallow it so the full text is still written.
        segments = [{"content": "hello", "begin": 0.0}]
        chunks, warning = qwen.build_chunks(segments)
        self.assertEqual(chunks, [])
        self.assertIsNotNone(warning)
        self.assertIn("KeyError", warning)


class PlanBatchesTests(unittest.TestCase):
    """F213 — full chunks batch together; the (usually short) last chunk always decodes alone."""

    def test_full_chunks_batch_and_the_last_runs_alone(self):
        self.assertEqual(qwen.plan_batches(6, 4), [[0, 1, 2, 3], [4], [5]])
        self.assertEqual(qwen.plan_batches(5, 4), [[0, 1, 2, 3], [4]])
        self.assertEqual(qwen.plan_batches(2, 4), [[0], [1]])

    def test_single_or_no_chunk(self):
        self.assertEqual(qwen.plan_batches(1, 4), [[0]])
        self.assertEqual(qwen.plan_batches(0, 4), [])


class GreedyDecodeRowsTests(unittest.TestCase):
    """F213 — each row collects until its own EOS while the batch keeps stepping for the others."""

    def test_rows_finish_independently(self):
        script = [[5, 6], [7, 99], [8, 9], [99, 10], [11, 12]]  # per step: next token per row
        steps = iter(script)
        rows = qwen.greedy_decode_rows([1, 2], lambda tokens: next(steps), {99}, max_tokens=50)
        self.assertEqual(rows, [[1, 5, 7, 8], [2, 6]])

    def test_max_tokens_bounds_a_row_that_never_ends(self):
        rows = qwen.greedy_decode_rows([1], lambda tokens: [tokens[0] + 1], {99}, max_tokens=3)
        self.assertEqual(rows, [[1, 2, 3]])

    def test_eos_as_first_token_gives_an_empty_row(self):
        calls = []
        rows = qwen.greedy_decode_rows([99, 4], lambda t: (calls.append(t), [99, 99])[1], {99}, 10)
        self.assertEqual(rows, [[], [4]])
        self.assertEqual(calls, [[99, 4]])


class SegmentsForTests(unittest.TestCase):
    def test_segment_bounds_use_the_real_chunk_length(self):
        chunks = [([0.0] * 32000, 0.0), ([0.0] * 16000, 2.0)]
        self.assertEqual(
            qwen.segments_for(chunks, ["a", "b"]),
            [{"text": "a", "start": 0.0, "end": 2.0}, {"text": "b", "start": 2.0, "end": 3.0}],
        )


class TranscribeFallbackTests(unittest.TestCase):
    """F213 — the sequential library path is the safety net for the batched decoder."""

    def test_batched_failure_falls_back_to_sequential_generate(self):
        calls = []

        def generate(audio, **kwargs):
            calls.append(kwargs)
            return SimpleNamespace(text="fallback", segments=[])

        asr = SimpleNamespace(generate=generate)  # no batched-path internals at all
        result = qwen.transcribe(asr, [0.0] * 32000, "auto", chunk_duration=60.0, batch_size=4)
        self.assertEqual(result.text, "fallback")
        self.assertEqual(calls[0]["chunk_duration"], 60.0)
        self.assertEqual(calls[0]["language"], "auto")
        self.assertTrue(calls[0]["verbose"])


def _install_fake_mlx(transcription, aligner_items=None):
    """Inject fake mlx / numpy / mlx_audio modules so main() runs without the real models. Both the
    ASR model and the aligner load through the same fake load_model (keyed on 'aligner' in the path)."""
    core = ModuleType("mlx.core")
    core.clear_cache = lambda: None
    mlx = ModuleType("mlx")
    mlx.core = core
    numpy = ModuleType("numpy")
    numpy.asarray = lambda x: x
    utils = ModuleType("mlx_audio.stt.utils")
    utils.load_audio = lambda path: [0.0] * 32000

    def load_model(path):
        if "aligner" in path:
            return SimpleNamespace(generate=lambda *a, **k: SimpleNamespace(items=aligner_items or []))
        return SimpleNamespace(generate=lambda *a, **k: transcription)

    utils.load_model = load_model
    stt = ModuleType("mlx_audio.stt")
    stt.utils = utils
    mlx_audio = ModuleType("mlx_audio")
    mlx_audio.stt = stt
    # F240: main() patches the qwen3_asr module's mask builder before loading any model, so the fake
    # tree has to carry one for the patch to land on.
    qwen3_asr = ModuleType("mlx_audio.stt.models.qwen3_asr.qwen3_asr")
    qwen3_asr.create_additive_causal_mask = lambda N, offset=0: _StockMaskArray(N, offset)
    qwen3_asr_pkg = ModuleType("mlx_audio.stt.models.qwen3_asr")
    qwen3_asr_pkg.qwen3_asr = qwen3_asr
    models = ModuleType("mlx_audio.stt.models")
    models.qwen3_asr = qwen3_asr_pkg
    stt.models = models
    for name, module in {
        "mlx": mlx, "mlx.core": core, "numpy": numpy,
        "mlx_audio": mlx_audio, "mlx_audio.stt": stt, "mlx_audio.stt.utils": utils,
        "mlx_audio.stt.models": models,
        "mlx_audio.stt.models.qwen3_asr": qwen3_asr_pkg,
        "mlx_audio.stt.models.qwen3_asr.qwen3_asr": qwen3_asr,
    }.items():
        sys.modules[name] = module
    return qwen3_asr


def _run_main(transcription, language="auto", aligner_items=None):
    fake_qwen3_asr = _install_fake_mlx(transcription, aligner_items=aligner_items)
    directory = tempfile.mkdtemp()
    output = os.path.join(directory, "out.json")
    audio = os.path.join(directory, "audio.wav")
    open(audio, "w").close()
    sys.argv = [
        "qwen_transcribe.py",
        "--model", os.path.join(directory, "model"),
        "--aligner", os.path.join(directory, "aligner"),
        "--audio", audio,
        "--output", output,
        "--language", language,
    ]
    code = qwen.main()
    payload = None
    if os.path.exists(output):
        with open(output, encoding="utf-8") as handle:
            payload = json.load(handle)
    return code, payload, fake_qwen3_asr


class EmptyTranscriptTests(unittest.TestCase):
    """F53 — an empty/silent clip must exit 0 with an empty payload, not raise a traceback."""

    def test_empty_text_writes_empty_payload_and_exits_zero(self):
        transcription = SimpleNamespace(text="   ", segments=[])
        code, payload, _module = _run_main(transcription)
        self.assertEqual(code, 0)
        self.assertIsNotNone(payload)
        self.assertEqual(payload["text"], "")
        self.assertEqual(payload["alignedItems"], [])

    def test_main_installs_the_fused_mask_before_loading_models(self):
        """F240 — the patch has to be in place for both the ASR decoder and the forced aligner."""
        _code, _payload, module = _run_main(SimpleNamespace(text="   ", segments=[]))
        self.assertTrue(getattr(module, "_whispermeet_fused_mask", False))
        self.assertIsNone(module.create_additive_causal_mask(1, offset=5).astype("float16"))


class _ScriptedStep:
    """A fake batched decoder step for F240.

    Each ORIGINAL row emits its own scripted token sequence, independent of which rows are still
    alive, so a test can assert that eviction changes only the WIDTH the step is called with and
    never the tokens a row produces. `widths` records the batch width of every call.

    `evictable=False` deliberately leaves the instance with no `filter` attribute, which is how a
    plain callable (the three pre-F240 tests, and the sequential fallback) must still behave.
    """

    def __init__(self, scripts, evictable):
        self.scripts = scripts
        self.rows = list(range(len(scripts)))  # original row index per live position
        self.pos = [0] * len(scripts)
        self.widths = []
        if evictable:
            self.filter = self._filter

    def _filter(self, keep):
        self.rows = [self.rows[i] for i in keep]

    def __call__(self, tokens):
        self.widths.append(len(tokens))
        out = []
        for row in self.rows:
            index = self.pos[row]
            self.pos[row] = index + 1
            out.append(self.scripts[row][index] if index < len(self.scripts[row]) else 99)
        return out


class GreedyDecodeRowsEvictionTests(unittest.TestCase):
    """F240 — a row that hit EOS must stop being decoded, without changing any row's output.

    Measured motivation: over 12 real 60 s chunks at the shipped batch of 4, 2556 row-steps produced
    1937 useful tokens (24.2% discarded), and the batch holding two near-silent chunks discarded
    52.1% — rows of 7 and 21 tokens dragged through all 236 steps of their loudest neighbour.
    """

    SCRIPTS = [[5, 7, 8, 99], [6, 99]]
    FIRST = [1, 2]
    EXPECTED = [[1, 5, 7, 8], [2, 6]]

    def test_evicts_a_finished_row_and_keeps_every_output(self):
        step = _ScriptedStep(self.SCRIPTS, evictable=True)
        rows = qwen.greedy_decode_rows(self.FIRST, step, {99}, max_tokens=50)
        self.assertEqual(rows, self.EXPECTED)
        # Row 1 finishes on the third iteration, so the batch must narrow 2 -> 1 from then on.
        self.assertEqual(step.widths, [2, 2, 1, 1])

    def test_eviction_does_not_change_the_result(self):
        without = qwen.greedy_decode_rows(
            self.FIRST, _ScriptedStep(self.SCRIPTS, evictable=False), {99}, max_tokens=50
        )
        with_eviction = qwen.greedy_decode_rows(
            self.FIRST, _ScriptedStep(self.SCRIPTS, evictable=True), {99}, max_tokens=50
        )
        self.assertEqual(without, with_eviction)

    def test_a_plain_callable_without_filter_is_never_narrowed(self):
        """The pre-F240 contract: `step` may be a bare callable, and then every row is fed to the end."""
        step = _ScriptedStep(self.SCRIPTS, evictable=False)
        rows = qwen.greedy_decode_rows(self.FIRST, step, {99}, max_tokens=50)
        self.assertEqual(rows, self.EXPECTED)
        self.assertEqual(step.widths, [2, 2, 2, 2])

    def test_all_rows_finishing_together_never_calls_filter(self):
        """Nothing to evict when the whole batch ends on the same step — filter must not be called."""
        step = _ScriptedStep([[99], [99]], evictable=True)
        called = []
        step.filter = lambda keep: called.append(keep)
        rows = qwen.greedy_decode_rows([1, 2], step, {99}, max_tokens=50)
        self.assertEqual(rows, [[1], [2]])
        self.assertEqual(called, [])


class _StockMaskArray:
    """Stands in for the mx.array the stock mask builder returns, recording the dtype asked for."""

    def __init__(self, n, offset):
        self.n, self.offset, self.asked = n, offset, []

    def astype(self, dtype):
        self.asked.append(dtype)
        return self


class FusedAttentionMaskTests(unittest.TestCase):
    """F240 — the fused kernel's own mask replaces the materialized one where they are equivalent."""

    def _module(self):
        built = []

        def stock(N, offset=0):
            array = _StockMaskArray(N, offset)
            built.append(array)
            return array

        return SimpleNamespace(create_additive_causal_mask=stock), built

    def test_decode_step_resolves_to_no_mask(self):
        """L == 1: the stock mask row is all zeros, so `None` is exact and takes the fused path."""
        module, built = self._module()
        self.assertTrue(qwen.install_fused_attention_mask(module))
        self.assertIsNone(module.create_additive_causal_mask(1, offset=873).astype("float16"))
        self.assertEqual(built, [])  # the stock array is never even allocated

    def test_prefill_resolves_to_the_causal_string(self):
        """offset == 0: linds and rinds are both arange(N), i.e. a plain causal mask."""
        module, built = self._module()
        qwen.install_fused_attention_mask(module)
        self.assertEqual(module.create_additive_causal_mask(736).astype("float16"), "causal")
        self.assertEqual(module.create_additive_causal_mask(736, offset=0).astype("float16"), "causal")
        self.assertEqual(built, [])

    def test_any_other_shape_keeps_the_stock_array(self):
        """Not a shape this app reaches, but the patch must narrow behaviour nowhere."""
        module, built = self._module()
        qwen.install_fused_attention_mask(module)
        resolved = module.create_additive_causal_mask(4, offset=9).astype("float16")
        self.assertEqual(len(built), 1)
        self.assertIs(resolved, built[0])
        self.assertEqual((built[0].n, built[0].offset), (4, 9))
        self.assertEqual(built[0].asked, ["float16"])

    def test_install_is_idempotent(self):
        module, _ = self._module()
        self.assertTrue(qwen.install_fused_attention_mask(module))
        patched = module.create_additive_causal_mask
        self.assertFalse(qwen.install_fused_attention_mask(module))
        self.assertIs(module.create_additive_causal_mask, patched)

    def test_kill_switch_leaves_the_stock_builder_in_place(self):
        module, _ = self._module()
        stock = module.create_additive_causal_mask
        os.environ[qwen.FAST_ATTENTION_ENV] = "0"
        try:
            self.assertFalse(qwen.install_fused_attention_mask(module))
            self.assertIs(module.create_additive_causal_mask, stock)
        finally:
            del os.environ[qwen.FAST_ATTENTION_ENV]

    def test_enabled_by_default_and_only_zero_disables(self):
        self.assertTrue(qwen.fast_attention_enabled({}))
        self.assertTrue(qwen.fast_attention_enabled({qwen.FAST_ATTENTION_ENV: "1"}))
        self.assertFalse(qwen.fast_attention_enabled({qwen.FAST_ATTENTION_ENV: "0"}))


class CompletelySilentChunkTests(unittest.TestCase):
    """F243 — a chunk with no signal at all is not worth an encoder pass.

    The user's decision was explicit and narrow: drop a chunk only when it is COMPLETELY silent. So
    the threshold is read literally rather than as a voice-activity judgement — one least-significant
    bit of a 16-bit sample (about -90 dBFS) is the smallest non-zero signal the source format can
    represent, and anything above it is not *completely* silent. A sparse chunk that holds a few
    quiet words is NOT silent and must still be transcribed; that case is what the tests below pin.
    """

    def test_digital_silence_is_silent(self):
        self.assertTrue(qwen.is_completely_silent(0.0))

    def test_one_16_bit_lsb_is_still_silent(self):
        # Exactly at the threshold: a single bit of dither is not audible content.
        self.assertTrue(qwen.is_completely_silent(1.0 / 32768))

    def test_anything_above_the_threshold_is_not_silent(self):
        self.assertFalse(qwen.is_completely_silent(1.0 / 32768 * 1.01))
        self.assertFalse(qwen.is_completely_silent(0.001))
        self.assertFalse(qwen.is_completely_silent(0.5))

    def test_a_single_quiet_sample_keeps_the_whole_chunk(self):
        """The safety property: peak, not average. One word in 60 s of room tone must survive."""
        chunks = [([0.0] * 9_999 + [0.02], 0.0)]
        self.assertEqual(qwen.silent_chunk_indices(chunks, _peak), set())

    def test_only_the_silent_chunks_are_selected(self):
        chunks = [
            ([0.0] * 10, 0.0),            # digital silence
            ([0.0, 0.3, -0.4], 60.0),     # speech
            ([1e-9] * 10, 120.0),         # far below one LSB
            ([0.0, 1.0 / 32768], 180.0),  # exactly at the threshold
            ([0.0, 0.01], 240.0),         # quiet but real
        ]
        self.assertEqual(qwen.silent_chunk_indices(chunks, _peak), {0, 2, 3})

    def test_an_empty_chunk_counts_as_silent_and_never_raises(self):
        self.assertEqual(qwen.silent_chunk_indices([([], 0.0)], _peak), {0})

    def test_no_chunks_selects_nothing(self):
        self.assertEqual(qwen.silent_chunk_indices([], _peak), set())


def _peak(chunk_audio):
    """The pure-Python stand-in for the numpy peak the helper is given in production."""
    return max((abs(sample) for sample in chunk_audio), default=0.0)


class DecodingIndicesTests(unittest.TestCase):
    """F243 — which members of a planned batch still need decoding, and in what order."""

    def test_silent_members_are_removed_and_order_is_kept(self):
        # Order matters: `_decode_batch`'s results are zipped back against this list positionally,
        # so a reordering would attach every transcript to the wrong chunk.
        self.assertEqual(qwen.decoding_indices([0, 1, 2, 3], {1}), [0, 2, 3])
        self.assertEqual(qwen.decoding_indices([4, 5, 6], {4, 6}), [5])

    def test_a_fully_silent_batch_decodes_nothing(self):
        self.assertEqual(qwen.decoding_indices([7], {7}), [])
        self.assertEqual(qwen.decoding_indices([0, 1], {0, 1}), [])

    def test_no_silence_leaves_the_batch_untouched(self):
        self.assertEqual(qwen.decoding_indices([0, 1, 2, 3], set()), [0, 1, 2, 3])

    def test_silent_indices_outside_this_batch_are_irrelevant(self):
        self.assertEqual(qwen.decoding_indices([0, 1], {5, 9}), [0, 1])


class JoinedTextTests(unittest.TestCase):
    """F243 — a silent chunk must add no words and no stray whitespace."""

    def test_empty_chunks_contribute_nothing(self):
        self.assertEqual(qwen.joined_text(["alpha", "", "beta"]), "alpha beta")
        self.assertEqual(qwen.joined_text(["", "", "only"]), "only")
        self.assertEqual(qwen.joined_text(["alpha", "", ""]), "alpha")

    def test_output_is_unchanged_when_nothing_is_silent(self):
        """The regression guard: identical to the pre-F243 `" ".join(texts)` for non-empty texts."""
        texts = ["one", "two", "three"]
        self.assertEqual(qwen.joined_text(texts), " ".join(texts))

    def test_all_silent_yields_an_empty_transcript(self):
        # The headline case the gate exists for — a recording left running after everyone left.
        # QwenASRClient turns this into its designed "no speech was detected" message.
        self.assertEqual(qwen.joined_text(["", "", ""]), "")

    def test_an_undecoded_chunk_raises_rather_than_being_skipped(self):
        """A `None` slot is a batch-plan bug, not an empty transcript; it must fail loudly so
        `transcribe` falls back to the library's sequential decode instead of shipping a hole."""
        with self.assertRaises(ValueError):
            qwen.joined_text(["alpha", None, "beta"])


class JoinedTextCJKBoundaryTests(unittest.TestCase):
    """F562 — a chunk boundary joined with an ASCII space even between two characters that would
    never have one: Chinese and Japanese carry no word spaces, so every ASR_CHUNK_SECONDS (60 s)
    boundary put one inside a sentence, often mid-word. mlx-audio 0.3.1's own
    `mlx_audio/stt/models/qwen3_asr/qwen3_asr.py:1143` does the same unconditional
    `" ".join(all_texts)`, which is what this file mirrored until now.
    """

    def test_a_cjk_to_cjk_boundary_gets_no_space(self):
        # The ticket's own example, split at the chunk boundary.
        self.assertEqual(
            qwen.joined_text(["我们明天开会", "然后讨论预算。"]),
            "我们明天开会然后讨论预算。",
        )

    def test_a_cjk_boundary_across_full_width_punctuation_gets_no_space(self):
        self.assertEqual(qwen.joined_text(["你好。", "谢谢。"]), "你好。谢谢。")

    def test_a_latin_to_latin_boundary_still_gets_a_space(self):
        # The pre-F562 case, unchanged: this is the regression guard for the common path.
        self.assertEqual(qwen.joined_text(["hello", "world"]), "hello world")

    def test_a_code_switched_boundary_keeps_the_space_either_direction(self):
        # Only ONE side CJK is exactly the boundary a word separator still means something —
        # F562 must not turn a code-switched meeting's transcript into one run-on word.
        self.assertEqual(qwen.joined_text(["开会", "with John"]), "开会 with John")
        self.assertEqual(qwen.joined_text(["regarding budget", "预算的问题"]), "regarding budget 预算的问题")

    def test_three_chunks_mix_cjk_and_latin_boundaries_independently(self):
        self.assertEqual(
            qwen.joined_text(["我们讨论了", "budget", "然后决定了"]),
            "我们讨论了 budget 然后决定了",
        )

    def test_a_silent_chunk_between_two_cjk_chunks_is_still_skipped_with_no_space(self):
        # Silence contributes nothing either way — F243's own guarantee, unaffected by F562.
        self.assertEqual(qwen.joined_text(["开会", "", "讨论"]), "开会讨论")


class DegenerateCycleLengthTests(unittest.TestCase):
    """F260 — the pure tail-cycle detector behind the decoder's repetition guard.

    Real exhibit it exists for: a six-second chunk decoded to `"No, "` x4034 (~8,000 tokens), i.e.
    the loop stopped only because it hit `ASR_MAX_TOKENS`. Qwen3-ASR's greedy decode has no
    repetition penalty, so nothing else ends a cycle.
    """

    def test_no_cycle_in_ordinary_output(self):
        self.assertIsNone(qwen.degenerate_cycle_length(list(range(40))))

    def test_a_single_token_repeated_to_the_threshold_is_a_cycle_of_one(self):
        tokens = [7] * qwen.ASR_MAX_CYCLE_REPS
        self.assertEqual(qwen.degenerate_cycle_length(tokens), 1)

    def test_one_repeat_short_of_the_threshold_is_not_a_cycle(self):
        # The false-positive guard: genuine speech does repeat a word a handful of times.
        tokens = [7] * (qwen.ASR_MAX_CYCLE_REPS - 1)
        self.assertIsNone(qwen.degenerate_cycle_length(tokens))

    def test_a_two_token_cycle_is_detected_at_its_own_length(self):
        tokens = [4, 9] * qwen.ASR_MAX_CYCLE_REPS
        self.assertEqual(qwen.degenerate_cycle_length(tokens), 2)

    def test_a_cycle_longer_than_the_window_is_not_detected(self):
        block = list(range(qwen.ASR_MAX_CYCLE_LEN + 1))
        self.assertIsNone(qwen.degenerate_cycle_length(block * qwen.ASR_MAX_CYCLE_REPS))

    def test_a_cycle_that_was_broken_by_real_speech_is_not_flagged(self):
        tokens = [7] * qwen.ASR_MAX_CYCLE_REPS + [1, 2, 3, 4]
        self.assertIsNone(qwen.degenerate_cycle_length(tokens))


class _CyclingStep:
    """A `step` that feeds one fixed cycle forever — the shape a stuck decoder produces."""

    def __init__(self, cycle, rows=1, evictable=False):
        self.cycle = cycle
        self.calls = 0
        self.widths = []
        self.rows = rows
        if evictable:
            self.filter = lambda keep: None

    def __call__(self, tokens):
        self.widths.append(len(tokens))
        token = self.cycle[self.calls % len(self.cycle)]
        self.calls += 1
        return [token] * len(tokens)


class GreedyDecodeRepetitionGuardTests(unittest.TestCase):
    """F260 — a stuck row must stop at the guard, not run to `max_tokens`.

    F421 note: these two rows are pure cycles from token zero, so `degenerate_cycle_length` trips at
    exactly `ASR_MAX_CYCLE_REPS` real repeats (no prefix to shift the stride-aligned check off that
    count — see `LoopGuardTrimTests` for a case where it does). `trim_cycle_tail` then cuts each back
    to its one surviving copy, which is what these assertions now pin instead of the pre-F421 sixteen.
    """

    def test_a_single_token_loop_stops_at_the_guard_not_max_tokens(self):
        rows = qwen.greedy_decode_rows([7], _CyclingStep([7]), {99}, max_tokens=4096)
        self.assertEqual(rows, [[7]])

    def test_a_two_token_loop_stops_at_the_guard(self):
        rows = qwen.greedy_decode_rows([4], _CyclingStep([9, 4]), {99}, max_tokens=4096)
        self.assertEqual(rows[0], [4, 9])

    def test_the_guard_never_runs_to_the_token_ceiling(self):
        """The regression this ticket is about: 8,192 tokens of one repeated unit."""
        rows = qwen.greedy_decode_rows([7], _CyclingStep([7]), {99}, max_tokens=qwen.ASR_MAX_TOKENS)
        self.assertLess(len(rows[0]), 64)

    def test_a_short_natural_repetition_is_decoded_in_full(self):
        """"No, no, no." is real speech; only a machine says it sixteen times running."""
        script = [[5, 5, 5, 8, 99]]
        step = _ScriptedStep(script, evictable=False)
        rows = qwen.greedy_decode_rows([5], step, {99}, max_tokens=50)
        self.assertEqual(rows, [[5, 5, 5, 5, 8]])

    def test_a_guarded_row_is_evicted_and_its_neighbour_keeps_decoding(self):
        """It must exit through F240's eviction path, not a second exit of its own.

        A single stuck row cannot show this: the loop breaks on `all(done)` before it ever evicts,
        which `test_all_rows_finishing_together_never_calls_filter` already pins. So batch a stuck
        row against a healthy one and watch the width narrow while the neighbour finishes intact.
        """
        stuck = [7] * 40
        healthy = list(range(100, 130)) + [99]
        step = _ScriptedStep([stuck, healthy], evictable=True)
        rows = qwen.greedy_decode_rows([7, 100], step, {99}, max_tokens=4096)

        # F421: eviction is orthogonal to trimming — the stuck row still leaves through this same
        # `keep`/eviction path, but its retired output is now the one surviving copy of its cycle.
        self.assertEqual(rows[0], [7])
        self.assertEqual(rows[1], [100] + healthy[:-1])
        # The batch starts at 2 and narrows to 1 once the guard retires the stuck row.
        self.assertEqual(step.widths[0], 2)
        self.assertEqual(step.widths[-1], 1)


class LoopGuardTrimTests(unittest.TestCase):
    """F421 — a row the F260 guard retires keeps one copy of its cycle, not every repeat it emitted.

    The real bug: a Qwen transcript carried `"操！"` sixteen times running, because F260 stopped the
    row from decoding further but never touched what it had already emitted. `trim_cycle_tail` is
    the fix; these tests drive it through `greedy_decode_rows`, the same entry point production uses,
    never the helper directly.
    """

    def test_a_two_token_cycle_trims_to_one_copy_at_its_own_length(self):
        """The literal shape of the user's bug: a two-token phrase (`操`, `！`) repeating forever."""
        CAO, BANG = 30919, 6313  # stand-ins for the two token ids behind "操" and "！"
        rows = qwen.greedy_decode_rows([CAO], _CyclingStep([BANG, CAO]), {99}, max_tokens=4096)
        self.assertEqual(rows[0], [CAO, BANG])

    def test_the_prefix_before_the_cycle_survives_trimming(self):
        """Real content ahead of a runaway loop must not be mistaken for part of it.

        This case also proves the guard's own repeat count cannot be assumed: with a one-token
        prefix in front of a single-token cycle, the stride-4 check does not land on exactly 16
        repeats — it first lands on 19 (see `trim_cycle_tail`'s docstring) — so a trim that assumed
        `ASR_MAX_CYCLE_REPS - 1` copies would leave three redundant tokens behind. `PREFIX` is real,
        non-cycle content and must come through untouched, with exactly one `CYCLE` token after it.
        """
        PREFIX, CYCLE = 1000, 9
        rows = qwen.greedy_decode_rows([PREFIX], _CyclingStep([CYCLE]), {99}, max_tokens=4096)
        self.assertEqual(rows[0], [PREFIX, CYCLE])

    def test_an_eos_row_is_never_trimmed(self):
        step = _ScriptedStep([[3, 99], [4, 5, 99]], evictable=False)
        rows = qwen.greedy_decode_rows([1, 2], step, {99}, max_tokens=10)
        self.assertEqual(rows, [[1, 3], [2, 4, 5]])

    def test_a_row_that_reaches_max_tokens_is_never_trimmed(self):
        rows = qwen.greedy_decode_rows([1], lambda tokens: [tokens[0] + 1], {99}, max_tokens=6)
        self.assertEqual(rows, [[1, 2, 3, 4, 5, 6]])

    def test_a_mixed_batch_trims_only_the_cycling_row(self):
        """One row cycles (with a prefix, so its real repeat count is again 19, not 16), one hits EOS
        immediately, and one is fed all the way to `max_tokens` without ever cycling or finishing —
        all three share a batch, and only the cycling row's output is touched."""

        class _MixedStep:
            def __init__(self):
                self.next_value = 300

            def __call__(self, tokens):
                out = []
                for position in range(len(tokens)):
                    if position == 0:
                        out.append(9)  # keeps the row 0 cycle going
                    elif position == 1:
                        out.append(99)  # row 1 already finished; this value is never used
                    else:
                        out.append(self.next_value)
                        self.next_value += 1
                return out

        rows = qwen.greedy_decode_rows([1000, 5, 200], _MixedStep(), {99}, max_tokens=20)

        self.assertEqual(rows[0], [1000, 9])  # trimmed: prefix + one copy of the cycle
        self.assertEqual(rows[1], [5])  # untouched: finished on EOS
        self.assertEqual(  # untouched: ran to max_tokens, 20 distinct tokens
            rows[2], [200] + list(range(300, 319))
        )


class BatchedRoutingTests(unittest.TestCase):
    """F268 — the F260 repetition guard lives in the batched decoder, so a recording that skips
    the batched path is unguarded.

    Before this, `transcribe_batched` returned None for `len(chunks) <= 1`, sending every recording
    of 60 s or less (ASR_CHUNK_SECONDS) to mlx-audio's own sequential `generate`, where nothing stops
    a runaway cycle. Batching one chunk produces the same transcript — `segments_for` emits one
    {text,start,end} entry per chunk either way — it simply also gets the guard.
    """

    def test_a_single_chunk_is_decoded_on_the_guarded_path(self):
        # The whole ticket: this was False, which is what made short recordings unguarded.
        self.assertTrue(qwen.batched_decoding_supported(1))

    def test_several_chunks_are_still_batched(self):
        self.assertTrue(qwen.batched_decoding_supported(2))
        self.assertTrue(qwen.batched_decoding_supported(37))

    def test_no_chunks_declines_so_the_library_handles_the_empty_case(self):
        # Nothing to decode: leave it to `generate` rather than driving an empty batch.
        self.assertFalse(qwen.batched_decoding_supported(0))

    def test_the_threshold_is_one_chunk(self):
        self.assertEqual(qwen.ASR_MIN_BATCHED_CHUNKS, 1)

    # Deliberately no fallback test here: `TranscribeFallbackTests` (above) already covers it with
    # the same stub, arguments and assertion, and F268 does not change that path. A duplicate was
    # written and removed — it added no coverage, and it only reached `asr.generate` because
    # `import mlx.core` raises in this environment, not because of any routing decision. On a host
    # where mlx imports, `[0.0] * 32000` is one chunk that `silent_chunk_indices` marks silent
    # (peak 0), so `transcribe_batched` would return a non-None empty transcript and the assertion
    # would fail for a reason unrelated to what it claimed to test.


if __name__ == "__main__":
    unittest.main(verbosity=2)
