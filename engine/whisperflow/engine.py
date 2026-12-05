"""WhisperShell python engine — headless ASR worker.

Owns: ASR (whisper.cpp/mlx), transcript cleanup, dictionary/hotwords, correction
learning, history (SQLite). Owns NO TCC surface and NO UI.

Transport: newline-delimited JSON.
  stdin  = commands from the Swift shell
  stdout = protocol events to the shell  (JSON ONLY — nothing else may print here)
  stderr = diagnostics + whisper.cpp logs (shell captures to engine.log)

Audio arrives as base64 little-endian float32, already resampled to 16k mono by the
shell (AVAudioConverter), so there is no WAV round-trip on the hot path.

Protocol
--------
shell -> engine:
  {"t":"hello","config":{...}}          load model, warm up, reply "ready"
  {"t":"start","id":N}                  begin utterance N (clear audio accumulator)
  {"t":"audio","id":N,"pcm":"<b64f32>"} append audio frames
  {"t":"stop","id":N,"duration":F}      transcribe -> "final"
  {"t":"ping","seq":N}                  -> "health"
  {"t":"teach","wrong":..,"right":..}   explicit correction (menubar)
  {"t":"key","keycode":N,"char":"x"}    forwarded key-down during correction watch
  {"t":"stats_req"}                     -> "stats"
  {"t":"set_engine","engine":"mlx"|..}  hot-swap ASR backend, reply "ready"
  {"t":"shutdown"}                      clean exit

engine -> shell:
  {"t":"ready","engine":..,"model":..,"load_ms":N}
  {"t":"final","id":N,"raw":..,"text":..,"paste":true}
  {"t":"health","seq":N,"ok":true,"state":"idle"}
  {"t":"error","id":N,"msg":..}
  {"t":"notify","text":..,"level":"info"}     toast + Notification Center
  {"t":"watch","on":true|false}               forward key-downs? (correction watch)
  {"t":"stats","total":N,"today":N,"chars":N}
  {"t":"log","msg":..}                         engine diagnostic (optional)
"""
from __future__ import annotations

import base64
import json
import sys
import threading
import time
import wave
from concurrent.futures import ThreadPoolExecutor, TimeoutError as FuturesTimeout
from typing import Optional

import numpy as np

from . import paths
from . import cleanup as cleanup_mod
from .asr import make_asr
from .dictionary import WhisperDictionary
from .history import TranscriptionHistory
from .corrections import CorrectionTracker

SAMPLE_RATE = 16000
MIN_RECORDING_SECONDS = 0.5
# Whisper invents speech from a dead-silent buffer — it answers "Thank you." every
# single time (measured 2026-09-19). Real mic audio always carries a noise floor, so
# a buffer this quiet means the tap produced nothing (muted/dead mic), not quiet
# talking: speech at 3% gain still peaks 0.024, ~48x this gate. Note that energy
# CANNOT separate quiet speech from loud room noise (speech@3% rms 0.0047 sits BELOW
# room noise at rms 0.020) — that separation is the text-side job of
# cleanup.strip_hallucinated_script() and the alphanumeric check.
SILENCE_PEAK = 0.0005
BACKUP_MIN_SECONDS = 30.0
TRANSCRIBE_TIMEOUT_S = 30.0   # stuck-transcription guard (locked decision #5)

_STDOUT = sys.stdout
_STDERR = sys.stderr
_EMIT_LOCK = threading.Lock()


def _emit(obj: dict) -> None:
    """Write one protocol event to stdout. The ONLY thing allowed on stdout.
    Lock-guarded so partial-transcription (worker thread) can't interleave with
    final/health lines written from the main thread."""
    try:
        with _EMIT_LOCK:
            _STDOUT.write(json.dumps(obj, ensure_ascii=False) + "\n")
            _STDOUT.flush()
    except Exception:
        pass


def _log(msg: str) -> None:
    """Diagnostics go to stderr (shell captures to engine.log). Never stdout."""
    try:
        _STDERR.write(f"[engine] {msg}\n")
        _STDERR.flush()
    except Exception:
        pass


class Engine:
    def __init__(self) -> None:
        self.config = self._load_config()
        self.cleanup_mode = self.config.get("cleanup_mode", "regex")

        self.dictionary = WhisperDictionary(path=paths.dictionary_path())
        self.history = TranscriptionHistory(db_path=paths.history_db_path())
        self.corrections = CorrectionTracker(
            self.dictionary,
            on_learn=self._on_correction_learned,
            on_watch=self._on_watch_toggle,
        )

        self._asr = None
        self._pool = ThreadPoolExecutor(max_workers=1, thread_name_prefix="asr")
        self._buf: list[np.ndarray] = []
        self._cur_id: int = -1
        self._state: str = "loading"
        self._flushing: bool = False   # a live-preview partial transcription is in flight

    # ---- config ---------------------------------------------------------
    def _load_config(self) -> dict:
        try:
            p = paths.config_path()
            if p.exists():
                return json.loads(p.read_text())
        except Exception as e:
            _log(f"config load failed, using defaults: {e}")
        return {}

    def _apply_hello_config(self, cfg: Optional[dict]) -> None:
        if not cfg:
            return
        self.config.update(cfg)
        self.cleanup_mode = self.config.get("cleanup_mode", self.cleanup_mode)

    # ---- ASR lifecycle --------------------------------------------------
    def _build_and_warm_asr(self) -> None:
        engine_name = self.config.get("engine", "pywhispercpp")
        models_dir = str(paths.models_dir())
        t0 = time.time()
        self._asr = make_asr(engine_name, models_dir=models_dir, log_stream=_STDERR)
        self._asr.load()
        # warm the graph with a short silent buffer so the first real clip is hot
        try:
            self._asr.transcribe(np.zeros(SAMPLE_RATE // 2, dtype=np.float32))
        except Exception as e:
            _log(f"warm run note: {e}")
        load_ms = int((time.time() - t0) * 1000)
        self._state = "idle"
        _emit(
            {
                "t": "ready",
                "engine": self._asr.name,
                "model": getattr(self._asr, "model_name", self._asr.name),
                "load_ms": load_ms,
            }
        )
        _log(f"ready: engine={self._asr.name} load_ms={load_ms}")

    # ---- correction callbacks ------------------------------------------
    def _on_correction_learned(self, wrong: str, right: str) -> None:
        _emit({"t": "notify", "text": f"Dictionary updated: {wrong} → {right}", "level": "info"})

    def _on_watch_toggle(self, active: bool) -> None:
        _emit({"t": "watch", "on": bool(active)})

    # ---- audio ----------------------------------------------------------
    @staticmethod
    def _decode_pcm(b64: str) -> np.ndarray:
        return np.frombuffer(base64.b64decode(b64), dtype="<f4").astype(np.float32)

    def _handle_start(self, msg: dict) -> None:
        self._cur_id = int(msg.get("id", -1))
        self._buf = []
        self._state = "recording"

    def _handle_audio(self, msg: dict) -> None:
        pcm = msg.get("pcm")
        if not pcm:
            return
        try:
            self._buf.append(self._decode_pcm(pcm))
        except Exception as e:
            _log(f"audio decode error: {e}")

    def _handle_flush(self, msg: dict) -> None:
        """Live-preview: transcribe the audio accumulated so far and emit a raw
        partial. Fire-and-forget on the worker pool; skipped if one is already in
        flight or the buffer is too short. No cleanup/dictionary — speed over polish."""
        if self._flushing or self._state != "recording":
            return
        snapshot = list(self._buf)
        if not snapshot:
            return
        audio = np.concatenate(snapshot, axis=0).astype(np.float32)
        if audio.shape[0] < SAMPLE_RATE * 0.4:   # <0.4s, nothing worth previewing yet
            return
        if float(np.max(np.abs(audio))) < SILENCE_PEAK:
            return
        uid = int(msg.get("id", self._cur_id))
        self._flushing = True

        def _work():
            try:
                prompt = self.dictionary.get_hotwords_prompt() or None
                text = (self._asr.transcribe(audio, prompt) or "").strip()
                if text:
                    _emit({"t": "partial", "id": uid, "text": text})
            except Exception as e:
                _log(f"flush error: {e}")
            finally:
                self._flushing = False

        try:
            self._pool.submit(_work)
        except Exception:
            self._flushing = False

    def _handle_stop(self, msg: dict) -> None:
        uid = int(msg.get("id", self._cur_id))
        duration = float(msg.get("duration", 0.0))
        self._state = "transcribing"
        try:
            if not self._buf:
                self._finish_empty(uid)
                return
            audio = np.concatenate(self._buf, axis=0).astype(np.float32)
            self._buf = []
            if duration < MIN_RECORDING_SECONDS or audio.shape[0] < SAMPLE_RATE * MIN_RECORDING_SECONDS:
                self._finish_empty(uid)
                return
            if float(np.max(np.abs(audio))) < SILENCE_PEAK:
                _log(f"stop id={uid}: buffer is digital silence, skipping ASR")
                self._finish_empty(uid)
                return

            prompt = self.dictionary.get_hotwords_prompt() or None
            try:
                fut = self._pool.submit(self._asr.transcribe, audio, prompt)
                raw = fut.result(timeout=TRANSCRIBE_TIMEOUT_S)
            except FuturesTimeout:
                _log("transcription timed out (stuck-guard fired)")
                _emit({"t": "error", "id": uid, "msg": "transcription timeout"})
                self._state = "idle"
                return

            raw = (raw or "").strip()
            if not raw:
                _emit({"t": "notify", "text": "No speech detected", "level": "info"})
                self._finish_empty(uid)
                return

            # backup long recordings post-hoc (recovery), Application Support only
            if duration >= BACKUP_MIN_SECONDS:
                self._backup_wav(audio)

            cleaned = cleanup_mod.clean_transcript(raw, mode=self.cleanup_mode)
            cleaned = self.dictionary.apply(cleaned)

            try:
                self.history.save(duration, raw, cleaned)  # true raw vs cleaned
            except Exception as e:
                _log(f"history save failed: {e}")
                self._emergency_save(cleaned)

            if not cleaned.strip():
                _log(f"stop id={uid}: nothing left after cleanup (raw chars={len(raw)})")
                self._finish_empty(uid)
                return

            paste = True

            _emit({"t": "final", "id": uid, "raw": raw, "text": cleaned, "paste": paste})
            _log(f"final id={uid} chars={len(cleaned)} paste={paste}")

            if paste:
                # begin correction watch (shell will forward key-downs)
                try:
                    self.corrections.on_paste(cleaned)
                except Exception as e:
                    _log(f"corrections.on_paste error: {e}")
        except Exception as e:
            _log(f"stop handler error: {e!r}")
            _emit({"t": "error", "id": uid, "msg": str(e)})
        finally:
            self._state = "idle"

    def _finish_empty(self, uid: int) -> None:
        _emit({"t": "final", "id": uid, "raw": "", "text": "", "paste": False})
        self._state = "idle"

    def _backup_wav(self, audio: np.ndarray) -> None:
        try:
            path = paths.backups_dir() / f"backup_{int(time.time())}.wav"
            clamped = np.clip(audio, -1.0, 1.0)
            pcm16 = (clamped * 32767).astype(np.int16)
            with wave.open(str(path), "wb") as wf:
                wf.setnchannels(1)
                wf.setsampwidth(2)
                wf.setframerate(SAMPLE_RATE)
                wf.writeframes(pcm16.tobytes())
        except Exception as e:
            _log(f"backup wav failed: {e}")

    def _emergency_save(self, text: str) -> None:
        try:
            path = paths.state_dir() / f"emergency_{int(time.time())}.txt"
            path.write_text(text)
            _log(f"emergency save: {path}")
        except Exception:
            pass

    # ---- other commands -------------------------------------------------
    def _handle_teach(self, msg: dict) -> None:
        wrong = (msg.get("wrong") or "").strip()
        right = (msg.get("right") or "").strip()
        if not wrong or not right:
            return
        try:
            result = self.dictionary.add_correction(wrong, right)
            _emit({"t": "notify", "text": f"Learned: {wrong} → {right}", "level": "info"})
            _log(f"teach: {result}")
        except Exception as e:
            _log(f"teach error: {e}")
            _emit({"t": "error", "id": -1, "msg": f"teach failed: {e}"})

    def _handle_key(self, msg: dict) -> None:
        try:
            self.corrections.on_key_event(int(msg.get("keycode", -1)), msg.get("char"))
        except Exception as e:
            _log(f"key event error: {e}")

    def _handle_stats(self) -> None:
        try:
            s = self.history.stats() or {}
        except Exception:
            s = {}
        _emit(
            {
                "t": "stats",
                "total": int(s.get("total_count", s.get("total", 0)) or 0),
                "today": int(s.get("today_count", s.get("today", 0)) or 0),
                "chars": int(s.get("total_chars", s.get("chars", 0)) or 0),
            }
        )

    def _handle_set_engine(self, msg: dict) -> None:
        eng = (msg.get("engine") or "pywhispercpp").lower()
        self.config["engine"] = eng
        self._state = "loading"
        _log(f"swapping ASR engine -> {eng}")
        try:
            self._build_and_warm_asr()
        except Exception as e:
            _log(f"engine swap failed: {e}")
            _emit({"t": "error", "id": -1, "msg": f"engine swap failed: {e}"})

    # ---- main loop ------------------------------------------------------
    def run(self) -> None:
        # first: try loading model even before hello so warm-up overlaps shell UI
        for raw_line in sys.stdin:
            line = raw_line.strip()
            if not line:
                continue
            try:
                msg = json.loads(line)
            except Exception:
                _log(f"bad json: {line[:120]}")
                continue

            t = msg.get("t")
            if t == "hello":
                self._apply_hello_config(msg.get("config"))
                try:
                    self._build_and_warm_asr()
                except Exception as e:
                    _log(f"model load failed: {e!r}")
                    _emit({"t": "error", "id": -1, "msg": f"model load failed: {e}"})
            elif t == "ping":
                _emit({"t": "health", "seq": msg.get("seq"), "ok": True, "state": self._state})
            elif t == "start":
                self._handle_start(msg)
            elif t == "audio":
                self._handle_audio(msg)
            elif t == "flush":
                self._handle_flush(msg)
            elif t == "stop":
                self._handle_stop(msg)
            elif t == "teach":
                self._handle_teach(msg)
            elif t == "key":
                self._handle_key(msg)
            elif t == "stats_req":
                self._handle_stats()
            elif t == "set_engine":
                self._handle_set_engine(msg)
            elif t == "shutdown":
                _log("shutdown requested")
                break
            else:
                _log(f"unknown message type: {t}")

        self._pool.shutdown(wait=False, cancel_futures=True)


def main() -> None:
    # Keep stdout as the JSON protocol channel ONLY. Any stray print() from ported
    # modules (paths/corrections/etc.) must not corrupt it — route them to stderr.
    sys.stdout = _STDERR
    try:
        Engine().run()
    except KeyboardInterrupt:
        pass
    except Exception as e:  # never die silently
        _log(f"fatal: {e!r}")
        _emit({"t": "error", "id": -1, "msg": f"fatal: {e}"})
        sys.exit(1)


if __name__ == "__main__":
    main()
