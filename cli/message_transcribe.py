# homelab message read --via instagram and homelab video transcript: transcribe
# audio on this machine. Run by the CLI through uv with pinned packages (see
# runWhisper in message_instagram.go). Prints one JSON object per input file on stdout.
#
# Audio is decoded with ffmpeg rather than faster-whisper's own PyAV path,
# because PyAV 15+ rejects the metadata_errors argument faster-whisper passes.
import argparse
import json
import os
import subprocess
import sys

import numpy as np
from faster_whisper import WhisperModel


def decode(path):
    raw = subprocess.run(
        ["ffmpeg", "-nostdin", "-v", "error", "-i", path, "-f", "s16le", "-ac", "1", "-ar", "16000", "-"],
        capture_output=True,
        check=True,
    ).stdout
    return np.frombuffer(raw, np.int16).astype(np.float32) / 32768.0


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--lang", default="")
    ap.add_argument("--model", default="large-v3")
    ap.add_argument("files", nargs="+")
    args = ap.parse_args()
    threads = max(4, min(16, (os.cpu_count() or 8) // 2))
    model = WhisperModel(args.model, device="cpu", compute_type="int8", cpu_threads=threads)
    for path in args.files:
        try:
            segments, info = model.transcribe(decode(path), language=args.lang or None, beam_size=5, vad_filter=True)
            segs, shown = [], 0
            for s in segments:
                segs.append({"start": round(s.start, 2), "end": round(s.end, 2), "text": s.text})
                if s.end - shown >= 300:  # a progress line every 5 minutes of audio
                    shown = s.end
                    print(f"  {int(s.end) // 60} of {int(info.duration) // 60} min", file=sys.stderr, flush=True)
            out = {"file": path, "language": info.language, "duration": round(info.duration, 2), "segments": segs}
        except Exception as e:  # report per file, keep going
            out = {"file": path, "error": f"{type(e).__name__}: {e}"}
        print(json.dumps(out, ensure_ascii=False), flush=True)
        print(f"transcribed {os.path.basename(path)}", file=sys.stderr, flush=True)


if __name__ == "__main__":
    main()
