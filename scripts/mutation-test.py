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
    ("TranscriptLedger.swift", "if word.range.lowerBound >= watermark {", "if true {",
     "replayed words are appended again (no de-duplication)"),
    ("TranscriptLedger.swift", "advance(to: min(through, heardThrough))", "advance(to: through)",
     "an engine may finalize audio it has not heard"),
    ("TranscriptLedger.swift", "&& word.range.upperBound <= heardThrough", "",
     "a word reaching past the heard audio is accepted"),
    ("TranscriptLedger.swift", "if let last = gaps.last, last.upperBound == watermark {", "if let last = gaps.last, false {",
     "adjacent gaps are not merged"),
    ("TranscriptLedger.swift", "        watermark = position\n        trimVolatile()\n", "        watermark = position\n",
     "volatile words behind the watermark linger"),
    ("TranscriptionSession.swift", "let target = max(oldest, ledger.watermark - policy.replayPrerollFrames)",
     "let target = buffer.end", "failover skips replay of unfinalized audio"),
    ("TranscriptionSession.swift", "let target = max(oldest, ledger.watermark - policy.replayPrerollFrames)",
     "let target = max(oldest, ledger.watermark)", "pre-roll is ignored"),
    ("TranscriptionSession.swift", "if ledger.watermark < oldest {", "if false {",
     "evicted audio is skipped silently instead of declared lost"),
    ("TranscriptionSession.swift", "                ledger.declareGap(upTo: gapEnd)\n", "",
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
    ("TranscriptionSession.swift", "            if await race.settle(.failure(SpeechFailoverError.timedOut)) { work.cancel() }\n", "",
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
    ("TranscriptAuditor.swift", "if let settledThrough, settledThrough != audioEnd {", "if false, let settledThrough, settledThrough != audioEnd {",
     "auditor misses unsettled audio"),
    ("ScriptedEngine.swift", "            through = straddling.range.lowerBound\n", "",
     "scripted engine declares the middle of a word final"),
    ("TranscriptLedger.swift", "if overlapsGap(word.range) {", "if false {",
     "words inside a declared gap are counted as duplicates"),
    ("TranscriptLedger.swift", "} else if word.range.upperBound <= watermark {", "} else if true {",
     "words crossing the watermark are dropped as duplicates (seam loss is silent)"),
    ("TranscriptLedger.swift", "if previous.upperBound - word.range.lowerBound <= allowance {", "if false {",
     "every word crossing the watermark is dropped (no seam tolerance)"),
    ("TranscriptLedger.swift", "if previous.upperBound - word.range.lowerBound <= allowance {", "if true {",
     "a re-heard word crossing the watermark is appended again"),
    ("TranscriptLedger.swift", "                        declareGap(upTo: word.range.upperBound)\n                    }", "                    }",
     "a dropped seam word's audio is not declared lost"),
    ("TranscriptLedger.swift", "accept(max(word.range.lowerBound, previous.upperBound)..<word.range.upperBound, word, engine)",
     "accept(word.range, word, engine)", "an accepted seam word overlaps the previous word"),
    ("TranscriptLedger.swift", "for word in words.sorted(by: { $0.range.lowerBound < $1.range.lowerBound }) {",
     "for word in words {", "an out-of-order batch loses words"),
    ("TranscriptionSession.swift", "withDeadline(policy.startTimeout, onLate:", "withDeadline(policy.callTimeout, onLate:",
     "engine start uses the feed timeout"),
    ("TranscriptLedger.swift", "if previous.upperBound - word.range.lowerBound <= allowance {",
     "if previous.upperBound - word.range.lowerBound < allowance {", "overlap exactly at the seam allowance is dropped"),
    ("TranscriptLedger.swift", "let allowance = min(seamToleranceFrames, (previous.upperBound - previous.lowerBound) / 2)",
     "let allowance = seamToleranceFrames", "a short re-heard word passes as a new word (no half-length cap)"),
    ("TranscriptLedger.swift", "} else if word.range.upperBound - watermark <= seamToleranceFrames {", "} else if false {",
     "a repeat with a tiny tail declares a spurious loss"),
    ("TranscriptLedger.swift", "} else if word.range.upperBound - watermark <= seamToleranceFrames {",
     "} else if word.range.upperBound - watermark < seamToleranceFrames {", "a repeat tail exactly at the tolerance is declared lost"),
    ("TranscriptLedger.swift", "let allowance = min(seamToleranceFrames, (previous.upperBound - previous.lowerBound) / 2)",
     "let allowance = min(seamToleranceFrames, (previous.upperBound - previous.lowerBound) / 4)", "the half-length cap is a quarter"),
    ("TranscriptionSession.swift", "if !(await race.settle(.success(value))) { await onLate?(value) }",
     "await race.settle(.success(value))", "a stream that finished starting too late is never cancelled"),
    ("TranscriptLedger.swift", "            guard token.range.lowerBound < watermark else { return token }\n            return TranscriptToken(range: watermark..<token.range.upperBound, text: token.text, engine: token.engine)\n",
     "            return token.range.lowerBound < watermark ? nil : token\n", "the replacement's first guess at the seam is hidden"),
    ("TranscriptionSession.swift", "            finishTask?.cancel() // a finish() already waiting on the engine is interrupted too\n", "",
     "cancel() cannot interrupt a finish() waiting on the engine"),
    ("TranscriptLedger.swift", "            trimVolatile()\n            return clamped", "            return clamped",
     "accepted words leave stale volatile words behind"),
    ("TranscriptionSession.swift", "        if case .failed = state {\n            ledger.declareGap(upTo: buffer.end)\n", "        if case .failed = state {\n",
     "audio accepted after recognition stopped is left unsettled until finish"),
    ("TranscriptionSession.swift", "        await startTask?.value\n        while let running = pumpTask", "        while let running = pumpTask",
     "finish() during start settles early and the engine writes afterwards"),
    ("TranscriptionSession.swift", "                guard epoch == myEpoch else { continue }\n                await failOver(from: id, cause: FailureCause(call: .feed", "                await failOver(from: id, cause: FailureCause(call: .feed",
     "a cancelled call's failure starts a replacement engine"),
    ("TranscriptionSession.swift", "if failure == nil { overruns = Saturating.increment(overruns) }", "",
     "audio evicted before start is not counted as an overrun"),
    ("TranscriptionSession.swift", "where ledger.apply(event, from: engine, heardThrough: heardThrough)",
     "where ledger.apply(event, from: engine, heardThrough: buffer.end)", "over-claims are clamped to buffered, not heard, audio"),
    ("TranscriptionSession.swift", "            Task { await old.cancel() }\n", "", "abandoned streams are never told to cancel"),
    ("TranscriptAuditor.swift", "for (index, token) in tokens.enumerated() where !inBounds(token.range) {",
     "for (index, token) in tokens.enumerated() where false {", "auditor misses tokens outside the audio"),
]


def builds(root: str) -> bool:
    result = subprocess.run(["swift", "build", "--build-tests"], cwd=root, capture_output=True, text=True)
    return result.returncode == 0


def run_tests(root: str) -> bool:
    """True if the suite passes. A suite that hangs past the timeout counts as failing: some
    mutants make a test wait forever on an engine call that never returns."""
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
    head = subprocess.run(["git", "rev-parse", "--verify", "HEAD"], capture_output=True, text=True).stdout.strip()
    if not head:
        print("run this from a git checkout with at least one commit, so the result names the commit it tested")
        return 2
    dirty = subprocess.run(["git", "status", "--porcelain"], capture_output=True, text=True).stdout.strip()
    if dirty:
        print("the working tree has uncommitted changes; commit first so the result describes the commit it names")
        return 2
    version = subprocess.run(["swift", "--version"], capture_output=True, text=True).stdout.strip().splitlines()
    print(f"commit: {head}")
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
