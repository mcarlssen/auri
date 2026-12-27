"""Prepare a soak run: patch an Auri checkout and generate its fixtures.

usage: prepare.py <auri-checkout> <output-dir>

The patch makes the real app start listening and show its window without clicks.
It touches only the CI checkout; nothing here ships.
"""
import json, math, pathlib, random, struct, sys, uuid, wave
from datetime import datetime, timedelta, timezone

app, out = map(pathlib.Path, sys.argv[1:3])
random.seed(1)


def patch(name, old, new):
    path = app / name
    text = path.read_text()
    assert text.count(old) == 1, f"{name}: patch anchor not found"
    path.write_text(text.replace(old, new))


patch("Auri/App/AuriApp.swift", ".defaultLaunchBehavior(.suppressed)", ".defaultLaunchBehavior(.presented)")
patch(
    "Auri/UI/ViewModel/BirdDetectionViewModel.swift",
    "        await loadSpeciesWhenReady()\n\n        runtimeTask",
    """        await loadSpeciesWhenReady()
        setvbuf(stdout, nil, _IOLBF, 0)
        startListening()
        // Signals from soak.sh: freeze the main thread, or balloon past the memory limit.
        Task.detached {
            while !FileManager.default.fileExists(atPath: "/tmp/soak-stall") { try? await Task.sleep(nanoseconds: 1_000_000_000) }
            await MainActor.run { print("[Soak] stall begin"); Thread.sleep(forTimeInterval: 60); print("[Soak] stall end") }
            while !FileManager.default.fileExists(atPath: "/tmp/soak-balloon") { try? await Task.sleep(nanoseconds: 1_000_000_000) }
            let size = Int(ProcessInfo.processInfo.physicalMemory / 10 * 3)
            memset(UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 16384), 1, size)
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            await MainActor.run { print("[Soak] listeningAfterBalloon=\\(self.isListening)") }
        }
        Task.detached {
            while true {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                let t = Date()
                await MainActor.run {}
                print("[Soak] mainLagMs=\\(Int(Date().timeIntervalSince(t) * 1000))")
            }
        }

        runtimeTask""",
)

# A long-lived user's history: full 5,000 entries across 60 species.
now = datetime.now(timezone.utc)
history = [
    {
        "id": str(uuid.uuid4()).upper(), "birdName": f"Bird {n % 60}", "scientificName": f"Avis numerus{n % 60}",
        "confidence": 0.8, "timestamp": (now - timedelta(minutes=n)).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "birdId": 1000 + n % 60, "inferenceMs": 40, "source": "live",
    }
    for n in range(5000)
]
(out / "recognition-history.json").write_text(json.dumps(history))

# Two minutes of varied chirps over noise, so most windows yield some detection.
rate = 48_000
samples = [random.gauss(0, 0.01) for _ in range(rate * 120)]
t = 0.2
while t < 119:
    length = random.uniform(0.05, 0.4)
    f0, f1 = random.uniform(1500, 7000), random.uniform(1500, 7000)
    start, phase = int(t * rate), 0.0
    count = int(length * rate)
    for i in range(count):
        phase += 2 * math.pi * (f0 + (f1 - f0) * i / count) / rate
        samples[start + i] += 0.3 * math.sin(math.pi * i / count) * math.sin(phase)
    t += length + random.uniform(0.02, 0.5)
with wave.open(str(out / "birds.wav"), "wb") as f:
    f.setnchannels(1); f.setsampwidth(2); f.setframerate(rate)
    f.writeframes(b"".join(struct.pack("<h", int(max(-1, min(1, s)) * 32767)) for s in samples))
