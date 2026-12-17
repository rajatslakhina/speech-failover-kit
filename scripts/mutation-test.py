#!/usr/bin/env python3
"""Mutation check: break the library one load-bearing change at a time and require the test suite
to fail for every mutant. Run from the package root: python3 scripts/mutation-test.py

Each mutant is applied to a scratch copy of the package, so the working tree is never modified.
Each mutant must compile; a mutant that does not compile is reported as a setup error, not
counted as killed. Exit status is non-zero if any mutant survives or fails to compile.
"""
import os
import shutil
import signal
import subprocess
import sys
import tempfile

SRC = "Sources/SpeechFailover/"

# (file, exact original text, replacement, what the mutant breaks)
MUTANTS = [
    ("TranscriptLedger.swift", "guard word.range.lowerBound >= watermark else {", "guard true else {",
     "replayed words are appended again (no de-duplication)"),
    ("TranscriptLedger.swift", "advance(to: min(through, heardThrough))", "advance(to: through)",
     "an engine may finalize audio it has not heard"),
    ("TranscriptLedger.swift", "&& word.range.upperBound <= heardThrough", "",
     "a word reaching past the heard audio is accepted"),
    ("TranscriptLedger.swift", "if let last = gaps.last, last.upperBound == watermark {", "if let last = gaps.last, false {",
     "adjacent gaps are not merged"),
    ("TranscriptLedger.swift", "volatile.removeAll { $0.range.lowerBound < watermark }", "",
     "volatile words behind the watermark linger"),
    ("TranscriptionSession.swift", "let target = max(oldest, ledger.watermark - policy.replayPrerollFrames)",
     "let target = buffer.end", "failover skips replay of unfinalized audio"),
    ("TranscriptionSession.swift", "let target = max(oldest, ledger.watermark - policy.replayPrerollFrames)",
     "let target = max(oldest, ledger.watermark)", "pre-roll is ignored"),
    ("TranscriptionSession.swift", "if ledger.watermark < oldest {", "if false {",
     "evicted audio is skipped silently instead of declared lost"),
    ("TranscriptionSession.swift", "                ledger.declareGap(upTo: next.start)\n", "",
     "overrun audio is skipped silently"),
    ("TranscriptionSession.swift", "if count >= policy.failuresPerEngine { exhausted.insert(failure.engine) }",
     "if count > policy.failuresPerEngine { exhausted.insert(failure.engine) }",
     "an engine gets one more failure than allowed"),
    ("TranscriptionSession.swift", "guard failoversUsed < policy.maxFailovers else {", "guard true else {",
     "failover budget is not enforced"),
    ("TranscriptionSession.swift", "        ledger.declareGap(upTo: buffer.end) // whatever no engine finalized\n", "",
     "finish leaves unfinalized audio unsettled"),
    ("TranscriptionSession.swift", "        ledger.declareGap(upTo: buffer.end)\n        if let failure {", "        if let failure {",
     "stopping recognition does not declare the remaining audio lost"),
    ("TranscriptionSession.swift", "            group.addTask {\n                try await sleep(timeout)\n                return nil\n            }\n", "",
     "engine calls have no timeout (a hung engine hangs the session)"),
    ("TranscriptionSession.swift", "heardThrough = max(heardThrough, next.end)", "heardThrough = next.start",
     "the session under-reports what the engine heard"),
    ("AudioRingBuffer.swift", "while retainedFrames > capacityFrames - chunk.frameCount, head < storage.count {",
     "while false, head < storage.count {", "replay buffer grows without bound"),
    ("AudioRingBuffer.swift", "if storage[mid].end > position { high = mid } else { low = mid + 1 }",
     "if storage[mid].end >= position { high = mid } else { low = mid + 1 }", "re-feeds a chunk already heard"),
    ("AudioRingBuffer.swift", "guard chunk.start >= end else {", "guard true else {",
     "overlapping audio is accepted"),
    ("Routing.swift", "} else if caps.isThermallyHeavy && conditions.thermal > heavyEngineThermalCeiling {",
     "} else if caps.isThermallyHeavy && conditions.thermal >= heavyEngineThermalCeiling {",
     "heavy engine rejected at the thermal ceiling"),
    ("Routing.swift", "} else if caps.residentMemoryMB > conditions.availableMemoryMB {",
     "} else if caps.residentMemoryMB >= conditions.availableMemoryMB {", "exact memory fit rejected"),
    ("TranscriptAuditor.swift", "} else if current.overlaps(previous) {", "} else if false {",
     "auditor misses duplicated audio"),
    ("TranscriptAuditor.swift", "if snapshot.isFinished && snapshot.watermark != snapshot.audioEnd {", "if false {",
     "auditor misses unsettled audio"),
    ("ScriptedEngine.swift", "            through = straddling.range.lowerBound\n", "",
     "scripted engine declares the middle of a word final"),
]


def builds(root: str) -> bool:
    result = subprocess.run(["swift", "build", "--build-tests"], cwd=root, capture_output=True, text=True)
    return result.returncode == 0


def run_tests(root: str) -> bool:
    """True if the suite passes. A suite that hangs past the timeout counts as failing: some
    mutants make a test wait forever on a store operation that never completes."""
    process = subprocess.Popen(["swift", "test", "--skip-build"], cwd=root, stdout=subprocess.DEVNULL,
                               stderr=subprocess.DEVNULL, start_new_session=True)
    try:
        return process.wait(timeout=120) == 0
    except subprocess.TimeoutExpired:
        os.killpg(process.pid, signal.SIGKILL)  # the test runner and every child it started
        process.wait()
        return False


def main() -> int:
    here = os.getcwd()
    head = subprocess.run(["git", "rev-parse", "HEAD"], capture_output=True, text=True).stdout.strip()
    version = subprocess.run(["swift", "--version"], capture_output=True, text=True).stdout.strip().splitlines()
    print(f"commit: {head or 'unknown'}")
    print(f"toolchain: {version[0] if version else 'unknown'}")
    survivors = []
    with tempfile.TemporaryDirectory() as scratch:
        root = os.path.join(scratch, "pkg")
        shutil.copytree(here, root, ignore=shutil.ignore_patterns(".build", ".git", ".swiftpm"))
        if not (builds(root) and run_tests(root)):
            print("baseline tests fail; fix them before mutating")
            return 2
        for index, (name, original, replacement, meaning) in enumerate(MUTANTS, start=1):
            path = os.path.join(root, SRC, name)
            with open(path) as handle:
                source = handle.read()
            if source.count(original) != 1:
                print(f"[{index:02d}] SETUP ERROR: pattern not found exactly once in {name}: {meaning}")
                survivors.append(meaning)
                continue
            with open(path, "w") as handle:
                handle.write(source.replace(original, replacement))
            if not builds(root):
                # A mutant that does not compile proves nothing about the tests.
                with open(path, "w") as handle:
                    handle.write(source)
                print(f"[{index:02d}] SETUP ERROR: mutant does not compile: {meaning}")
                survivors.append(meaning)
                continue
            killed = not run_tests(root)
            with open(path, "w") as handle:
                handle.write(source)
            print(f"[{index:02d}] {'killed  ' if killed else 'SURVIVED'} {meaning}")
            if not killed:
                survivors.append(meaning)
    print(f"\n{len(MUTANTS) - len(survivors)} of {len(MUTANTS)} mutants killed")
    return 1 if survivors else 0


if __name__ == "__main__":
    sys.exit(main())
