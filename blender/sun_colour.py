"""sun_colour.py — the colour temperature of DIRECT sunlight from the sun's elevation. One formula, used by room4.py and light_states.py.

  kelvin(h) = CCT of  B(lambda, 5778 K) x exp(-(tau_R + tau_a + tau_o) x m(h))
    B        Planck's law at the sun's effective temperature, 5778 K
    m(h)     relative air mass, Kasten & Young 1989 (Applied Optics 28, 4735): 1 / (sin h + 0.50572 (h + 6.07995)^-1.6364), h in degrees
    tau_R    Rayleigh optical depth, 0.008735 x lambda^-4.08 (lambda in micrometres; Hansen & Travis 1974)
    tau_a    aerosol, Angstrom's law beta x lambda^-1.3 with beta = 0.05 (clear air)
    tau_o    ozone, Chappuis band: a rough Gaussian round 600 nm, peak 0.04 (about 300 DU)
    to x, y  CIE 1931 observer in the analytic fit of Wyman, Sloan & Shirley 2013 (JCGT 2(2)); CCT by McCamy 1992
The pieces are textbook formulas written from memory on 2026-11-23; only the air-mass formula was checked again that day (same constants on
ftexploring.com/solar-energy/air-mass-and-insolation1.htm). No published table of direct-beam CCT against elevation was found to check the result;
it agrees within about 300 K with the rule-of-thumb values photographers quote (5 deg 3000 K, 10 deg 3500 K, 20 deg 4300 K, 30 deg 5000 K).
The table below is this formula evaluated (python3 blender/sun_colour.py prints it); kelvin() interpolates it, so Blender needs no numpy code path of its own.
"""
import math
TABLE = [(1, 1720), (2, 2060), (3, 2400), (5, 2930), (7, 3300), (9, 3590), (10, 3710), (12, 3900), (15, 4140), (20, 4420), (25, 4610), (30, 4750), (38, 4900), (45, 5000), (60, 5120), (90, 5200)]
def kelvin(elevation):
    """direct sun, kelvin, for an elevation in degrees (1 to 90), rounded to 10 K"""
    h = min(max(float(elevation), TABLE[0][0]), TABLE[-1][0])
    for (h0, k0), (h1, k1) in zip(TABLE, TABLE[1:]):
        if h <= h1: return int(round((k0 + (k1 - k0) * (h - h0) / (h1 - h0)) / 10.0) * 10)
def elevation(direction):
    """degrees above the horizon of a sun whose light TRAVELS along direction (x, y, z up)"""
    x, y, z = direction; return math.degrees(math.asin(-z / math.sqrt(x * x + y * y + z * z)))
def _model(h, beta=0.05):
    import numpy as np
    l = np.arange(380.0, 781.0, 5.0); um = l / 1000
    g = lambda mu, s1, s2: np.exp(-0.5 * ((l - mu) / np.where(l < mu, s1, s2)) ** 2)
    cmf = (1.056 * g(599.8, 37.9, 31.0) + 0.362 * g(442.0, 16.0, 26.7) - 0.065 * g(501.1, 20.4, 26.2), 0.821 * g(568.8, 46.9, 40.5) + 0.286 * g(530.9, 16.3, 31.1), 1.217 * g(437.0, 11.8, 36.0) + 0.681 * g(459.0, 26.0, 13.8))
    m = 1.0 / (math.sin(math.radians(h)) + 0.50572 * (h + 6.07995) ** -1.6364)
    s = 1.0 / (um ** 5 * (np.exp(14387.77 / (um * 5778.0)) - 1)) * np.exp(-(0.008735 * um ** -4.08 + beta * um ** -1.3 + 0.04 * np.exp(-0.5 * ((l - 600) / 55) ** 2)) * m)
    X, Y, Z = (float((s * c).sum()) for c in cmf); x, y = X / (X + Y + Z), Y / (X + Y + Z); n = (x - 0.3320) / (0.1858 - y)
    return 449 * n ** 3 + 3525 * n ** 2 + 6823.3 * n + 5520.33
if __name__ == "__main__":
    for h, k in TABLE: print(f"elevation {h:2d} deg: model {_model(h):6.0f} K, table {k} K")
