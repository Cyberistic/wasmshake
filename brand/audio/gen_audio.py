"""Music (Lyria 2) + SFX (ElevenLabs) via fal. Skips files that exist.
usage: python3 -I gen_audio.py [name ...]
"""
import json, os, sys, time, urllib.request, urllib.error
from concurrent.futures import ThreadPoolExecutor

KEY = os.environ["FAL_AI_API_KEY"]
OUT = os.path.dirname(os.path.abspath(__file__))

MUSIC = {
    "hero_bgm": "Playful upbeat indie-pop jingle for a cute tech product launch: bouncy marimba riff, plucky ukulele, "
                "glockenspiel sparkles, tight handclaps, punchy kick and snare, round synth bass, 120 BPM, major key, "
                "cheerful, confident, cartoon-commercial energy, clean modern mix, strong groove from the first beat, "
                "instrumental",
    "demo_bgm": "Light, groovy lo-fi indie pop for a product demo: warm electric piano chords, soft marimba melody, "
                "brushed drums with a laid-back swing, round bass, 95 BPM, friendly and curious, clean mix, "
                "instrumental",
    "monologue_bgm": "Whimsical dark gothic orchestral waltz in the style of a stop-motion film score: music box celesta, "
                     "pizzicato strings, bassoon, harpsichord arpeggios, building to a dramatic swell, D minor, "
                     "3/4 time, mischievous and theatrical, instrumental",
}
SFX = {
    "sfx_thud": ("Cartoon heavy box slamming onto a wooden floor, deep satisfying thud with a tiny bounce", 1.2),
    "sfx_rattle": ("Rapidly shaking a plastic bubble tea cup full of tapioca pearls and ice, energetic rattling", 3.0),
    "sfx_pop": ("Cute bubbly cartoon pop, short and bright", 0.6),
    "sfx_stamp": ("Rubber stamp slammed hard on paper on a desk, punchy thwack", 0.8),
    "sfx_whoosh": ("Quick playful cartoon whoosh swish", 0.7),
    "sfx_boing": ("Cartoon bouncy boing as a character springs into frame", 0.8),
    "sfx_tick": ("Fast mechanical counter ticking down rapidly, light clicky", 2.6),
    "sfx_click": ("Crisp soft UI click", 0.4),
}


def req(url, payload=None):
    h = {"Authorization": f"Key {KEY}"}
    data = json.dumps(payload).encode() if payload is not None else None
    if data:
        h["Content-Type"] = "application/json"
    r = urllib.request.Request(url, data=data, headers=h, method="POST" if data else "GET")
    try:
        with urllib.request.urlopen(r, timeout=120) as resp:
            return json.loads(resp.read())
    except urllib.error.HTTPError as e:
        raise RuntimeError(f"HTTP {e.code} {url}: {e.read()[:500]!r}")


def run(name, endpoint, payload, ext):
    out = os.path.join(OUT, f"{name}.{ext}")
    if os.path.exists(out):
        return print("skip", name)
    q = req(f"https://queue.fal.run/{endpoint}", payload)
    t0 = time.time()
    while req(q["status_url"])["status"] != "COMPLETED":
        if time.time() - t0 > 900:
            raise TimeoutError(name)
        time.sleep(4)
    d = req(q["response_url"])
    url = (d.get("audio") or d.get("audio_file") or {}).get("url") or d.get("url")
    urllib.request.urlretrieve(url, out)
    print(f"done {name} {time.time() - t0:.0f}s")


jobs = [(n, "fal-ai/lyria2", {"prompt": p, "negative_prompt": "vocals, singing, speech, lo-fi distortion, muddy mix"}, "wav")
        for n, p in MUSIC.items()]
jobs += [(n, "fal-ai/elevenlabs/sound-effects/v2", {"text": t, "duration_seconds": d, "prompt_influence": 0.6}, "mp3")
         for n, (t, d) in SFX.items()]
want = set(sys.argv[1:])
with ThreadPoolExecutor(6) as ex:
    futs = [ex.submit(run, *j) for j in jobs if not want or j[0] in want]
    for f in futs:
        try:
            f.result()
        except Exception as e:
            print("ERR", str(e)[:300])
