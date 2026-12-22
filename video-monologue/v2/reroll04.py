import os
exec(open("gen.py").read().split('if __name__ == "__main__":')[0])
base = [j for j in JOBS if j[0] == "04_shake"][0]
head = ("Camera pulls back as he spins to the gnarled black tree, grips the trunk with both hands and shakes it "
        "violently; pale violet leaves and paper scraps rain down; the cat leaps away. He shouts in a triumphant "
        "crescendo, with a short pause before each name and every word pronounced clearly: ")
lines = {
    "04_shake_a": "\"So I shook it. I shook it HARD! Made image optimization work... for Tan Stack Start... and Effect U.I.! We even got Thumb Hash!\"",
    "04_shake_b": "\"So I shook it. I shook it HARD! Image optimization... for Tan Stack Start! And for Effect, U-I! We even got Thumb Hash!\"",
}
from concurrent.futures import ThreadPoolExecutor
with ThreadPoolExecutor(2) as ex:
    list(ex.map(lambda kv: clip((kv[0], base[1], base[2], base[3], head + kv[1] + " Rustling branches, wind.")), lines.items()))
