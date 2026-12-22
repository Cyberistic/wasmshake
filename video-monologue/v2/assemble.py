"""Trim + concat the 6 Kling clips, lay the waltz under the dialogue (ducked), kill it on the crush.

usage: python3 -I assemble.py  ->  ../assets/monologue_v2_base.mp4
"""
import array, os, subprocess, wave

HERE = os.path.dirname(os.path.abspath(__file__))
OUT = os.path.join(HERE, "..", "assets", "monologue_v2_base.mp4")
MUSIC = os.path.join(HERE, "monologue_bgm_norm.wav")
HOLD = 2.6  # seconds of held last frame for the end card

# (clip, trim_start, trim_end_from_tail) from silencedetect
CUTS = [("01_price", 1.0, 0.3), ("02_fine", 0.9, 0.1), ("03_secret", 1.6, 0.45),
        ("04_shake", 0.9, 0.0), ("05_oh", 0.0, 0.0), ("06_crush", 0.0, 0.0)]


def dur(p):
    return float(subprocess.check_output(["ffprobe", "-v", "error", "-show_entries", "format=duration",
                                          "-of", "csv=p=0", p]).strip())


def loudest(wav_path, until):
    """time (s) of the loudest 50 ms window before `until` -> the crush impact."""
    w = wave.open(wav_path)
    rate, n = w.getframerate(), w.getnframes()
    s = array.array("h", w.readframes(n))[:: w.getnchannels()]
    win = rate // 20
    best, at = 0, 0
    for i in range(0, min(len(s), int(until * rate)) - win, win):
        e = sum(x * x for x in s[i:i + win:4])
        if e > best:
            best, at = e, i / rate
    return at


segs, t = [], 0.0
for name, a, b in CUTS:
    p = os.path.join(HERE, "clips", name + ".mp4")
    d = dur(p) - a - b
    segs.append((p, a, d, t))
    t += d
crush = segs[5][3] + loudest(os.path.join(HERE, "qa", "06_crush.wav"), 3.0)
total = t + HOLD
print(f"total {total:.2f}s  crush at {crush:.2f}s")
for p, a, d, st in segs:
    print(f"  {os.path.basename(p):14s} start {st:6.2f}  len {d:.2f}")

inputs, fc = [], []
for i, (p, a, d, _) in enumerate(segs):
    inputs += ["-i", p]
    fc.append(f"[{i}:v]trim={a}:{a + d},setpts=PTS-STARTPTS[v{i}];[{i}:a]atrim={a}:{a + d},asetpts=PTS-STARTPTS[a{i}]")
fc.append("".join(f"[v{i}][a{i}]" for i in range(6)) + "concat=n=6:v=1:a=1[vc][dlg]")
fc.append(f"[vc]tpad=stop_mode=clone:stop_duration={HOLD}[v]")
fc.append(f"[dlg]apad=pad_dur={HOLD}[dlgp];[dlgp]asplit[dlg1][dlgsc]")
# music: -15 dB bed, ducked by the voice, dead silent from the crush until the end card, back up for the tail
fc.append(f"[6:a]atrim=0:{total},asetpts=PTS-STARTPTS,volume=-9dB,"
          f"volume='if(between(t,{crush:.2f},{t - 0.2:.2f}),0,1)':eval=frame,afade=t=out:st={total - 1.2:.2f}:d=1.2[m]")
fc.append("[m][dlgsc]sidechaincompress=threshold=0.03:ratio=4:attack=15:release=250[md]")
fc.append("[dlg1][md]amix=inputs=2:duration=first:normalize=0,loudnorm=I=-16:TP=-1.5:LRA=11[a]")
cmd = ["ffmpeg", "-v", "error", "-y", *inputs, "-stream_loop", "2", "-i", MUSIC, "-filter_complex", ";".join(fc),
       "-map", "[v]", "-map", "[a]", "-c:v", "libx264", "-crf", "17", "-preset", "medium", "-pix_fmt", "yuv420p",
       "-r", "24", "-c:a", "aac", "-b:a", "192k", "-ar", "48000", OUT]
subprocess.run(cmd, check=True)
print("wrote", OUT, f"{dur(OUT):.2f}s")
