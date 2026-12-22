"""Monologue v2: relabel cube keyframes (Nano Banana Pro edit) + 6 Kling v3 Pro talking clips.

usage: python3 -I gen.py edit            # keyframe edits (skips existing)
       python3 -I gen.py clips [names..]  # all clips, or only the named ones (re-roll)
Outputs are skipped if they already exist; delete a file to regenerate it.
"""
import base64, json, os, subprocess, sys, time, urllib.request, urllib.error
from concurrent.futures import ThreadPoolExecutor

KEY = os.environ["FAL_AI_API_KEY"]
HERE = os.path.dirname(os.path.abspath(__file__))
KF = os.path.join(HERE, "keyframes")
CLIPS = os.path.join(HERE, "clips")

STYLE = "Tim Burton stop-motion claymation animation, gothic moonlit park, cobblestones, fog. "
VOICE = (" Voice: theatrical, slightly gravelly educated male voice, V-for-Vendetta cadence. "
         "Clear, crisp American English enunciation; every word fully intelligible; natural lip-sync. "
         "Speak ONLY the quoted line, exactly as written, nothing else. No music.")

JOBS = [
    ("01_price", "F0", "F1", "8",
     "Slow push-in on the gaunt pinstriped man on the park bench. He takes one slow audible slurp of purple "
     "taro boba through the striped straw, lowers the cup, and stares into the camera with haunted, theatrical "
     "gravity, speaking slowly: \"They said it was impossible. That Web Assembly is this... unshakable monster.\" "
     "The black cat tilts its head."),
    ("02_fine", "F1", "F2", "10",
     "He sets the boba cup on the bench and springs upright into an outraged orator pose, scarf whipping, "
     "bony hand chopping the air on each word: \"And Cloudflare wants fifty cents per thousand images... to "
     "resize. A. Picture!\" Then, defiant, pointing at the sky: \"So I ran it on their Workers. Myself.\" "
     "The black cat backs away."),
    ("03_secret", "F2", "F3", "8",
     "Rapid push-in to a tight close-up; he leans into the lens, eyes huge in amber lamplight, and whispers "
     "conspiratorially: \"But I looked inside the monster. Ninety-seven percent of it... never even runs.\" "
     "Mist swirls behind him."),
    ("04_shake", "F3", "F4", "10",
     "Camera pulls back as he spins to the gnarled black tree, grips the trunk with both hands and shakes it "
     "violently; pale violet leaves and paper scraps rain down; the cat leaps away. He shouts in a manic, "
     "triumphant crescendo, fast but every word clear: \"So I shook it. I shook it HARD! Made image optimization "
     "work for Tan-Stack Start and Effect U-I! We even got Thumb-Hash!\" Rustling branches, wind."),
    ("05_oh", "F4", "F5b", "6",
     "A loud wooden crack above. He freezes gripping the trunk and slowly looks up as a colossal cracked stone "
     "cube engraved \"DEAD CODE\" breaks loose from the branches and starts to fall. Quiet, small, stunned "
     "voice: \"...Oh. That's a lot of dead code.\" Deep stone rumble."),
    ("06_crush", "F5b", "F6c", "9",
     "The colossal stone cube engraved \"DEAD CODE\" drops straight down from the branches directly onto the man "
     "standing at the base of the tree, flattening him exactly where he stands, a thunderous stone crunch and a "
     "huge burst of cartoon red blood splattering across the cobblestones, the tree trunk and the bench, a cloud "
     "of clay dust. Two beats of silence. Only his striped scarf and one bony arm stick out from under the cube, "
     "still holding the purple boba cup upright in a growing red pool. The black cat pads over and sniffs the "
     "straw. A faint muffled voice from under the stone: \"...still cheaper than fifty cents.\""),
]

LABEL = ("Change ONLY the engraved text on the giant stone cube: replace \"unshaken.wasm 30.6 MB\" with the "
         "two words \"DEAD CODE\" carved in large bold glowing violet capital letters, on two lines. "
         "Keep everything else in the image exactly the same: composition, character, lighting, style.")
CRUSH = ("The giant stone cube engraved \"DEAD CODE\" (glowing violet letters) has fallen straight down and now rests "
         "on the cobblestones at the base of the gnarled tree, exactly where the man was standing, crushing him "
         "flat. Only his striped scarf and one pinstripe-sleeved bony arm stick out from under the front edge of "
         "the cube, the hand still holding the purple taro boba cup upright. Lots of cartoonish claymation red "
         "blood: a large glossy pool spreading from under the cube, splatters on the tree trunk, the cobblestones "
         "and the bench. Broken branches and dust. The black cat sits nearby looking at the cup. Same scene, same "
         "camera, lighting and Tim Burton stop-motion style as the input image.")
EDITS = [
    ("F5", "F5b", LABEL),
    ("F6", "F6b", LABEL),
    ("F5b", "F6c", CRUSH),
]


def uri(path):
    return "data:image/jpeg;base64," + base64.b64encode(open(path, "rb").read()).decode()


def req(url, payload=None):
    h = {"Authorization": f"Key {KEY}"}
    data = None
    if payload is not None:
        h["Content-Type"] = "application/json"
        data = json.dumps(payload).encode()
    r = urllib.request.Request(url, data=data, headers=h, method="POST" if data else "GET")
    try:
        with urllib.request.urlopen(r, timeout=120) as resp:
            return json.loads(resp.read())
    except urllib.error.HTTPError as e:
        raise RuntimeError(f"HTTP {e.code} {url}: {e.read()[:800]!r}")


def run(endpoint, payload, out, pick):
    if os.path.exists(out) and os.path.getsize(out) > 20000:
        print("skip", out, flush=True)
        return
    q = req(f"https://queue.fal.run/{endpoint}", payload)
    print("queued", os.path.basename(out), q["request_id"], flush=True)
    t0 = time.time()
    while True:
        s = req(q["status_url"])["status"]
        if s == "COMPLETED":
            break
        if s in ("FAILED", "CANCELLED") or time.time() - t0 > 1800:
            raise RuntimeError(f"{out}: {s}")
        time.sleep(5)
    url = pick(req(q["response_url"]))
    urllib.request.urlretrieve(url, out)
    print(f"done {os.path.basename(out)} {time.time() - t0:.0f}s", flush=True)


def edit(src, dst, prompt):
    out = os.path.join(KF, dst + ".raw.jpg")
    run("fal-ai/nano-banana-pro/edit",
        {"prompt": prompt, "image_urls": [uri(os.path.join(KF, src + ".jpg"))], "num_images": 1,
         "output_format": "jpeg", "aspect_ratio": "3:4"},
        out, lambda d: d["images"][0]["url"])
    subprocess.run(["magick", out, "-resize", "864x1152^", "-gravity", "center", "-extent", "864x1152",
                    "-quality", "92", os.path.join(KF, dst + ".jpg")], check=True)


def clip(job):
    name, a, b, dur, prompt = job
    run("fal-ai/kling-video/v3/pro/image-to-video",
        {"prompt": STYLE + prompt + VOICE, "start_image_url": uri(os.path.join(KF, a + ".jpg")),
         "end_image_url": uri(os.path.join(KF, b + ".jpg")), "duration": dur, "generate_audio": True,
         "cfg_scale": 0.5,
         "negative_prompt": "blur, distort, low quality, text distortion, morphing, realistic photo, "
                            "mumbling, slurred speech, extra words, subtitles, music"},
        os.path.join(CLIPS, name + ".mp4"), lambda d: d["video"]["url"])


if __name__ == "__main__":
    os.makedirs(CLIPS, exist_ok=True)
    stage, names = sys.argv[1], set(sys.argv[2:])
    if stage == "edit":
        with ThreadPoolExecutor(2) as ex:
            list(ex.map(lambda e: edit(*e), EDITS))
    elif stage == "clips":
        jobs = [j for j in JOBS if not names or j[0] in names]
        with ThreadPoolExecutor(6) as ex:
            list(ex.map(clip, jobs))
