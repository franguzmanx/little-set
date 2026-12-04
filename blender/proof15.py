"""One 720p trial of softer fill in G's left daylight recipe."""
from pathlib import Path
import runpy

g = runpy.run_path(str(Path(__file__).with_name("proof14g.py")))
recipe = g["left_state"]
recipe["front"]["level"] = 2.4
recipe["window"]["level"] = 3.4
recipe["front_right"] = {"level": .3, "kelvin": 6300}
if __name__ == "__main__":
    g["d"]["state_preview"]("hard sun left", "G", left_share=0)
