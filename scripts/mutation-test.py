#!/usr/bin/env python3
"""Mutation check: break the library one load-bearing change at a time and require the test suite
to fail for every mutant. Run from the package root: python3 scripts/mutation-test.py

Each mutant is applied to a scratch copy of the package, so the working tree is never modified.
Each mutant must compile; a mutant that does not compile is reported as a setup error, not
counted as killed. Exit status is non-zero if any mutant survives or fails to compile.

A test run is stopped when it passes TEST_TIMEOUT seconds or its processes together use more than
MUTATION_MEM_LIMIT_GB of memory (default 6): some mutants hang or grow without bound, and one
such run once grew to 85 GB. Stopping a run kills every process it started, not only its process
group, because `swift test` starts xctest in a group of its own.
"""
import ctypes
import os
import shutil
import signal
import subprocess
import sys
import tempfile
import time

SRC = "Sources/SpeechFailover/"
SCRATCH_PREFIX = "sfk-mutation-"
TEST_TIMEOUT = 120
MEM_LIMIT_BYTES = int(float(os.environ.get("MUTATION_MEM_LIMIT_GB", "6")) * 1024 ** 3)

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
    ("TranscriptionSession.swift", "                guard epoch == myEpoch, !isTerminal else { return }\n                if let failure {",
     "                if let failure {", "a start abandoned by cancel() is recorded as a failure"),
    ("TranscriptionSession.swift", "if gapEnd > heardThrough, heardThrough < buffer.evictedThrough, ledger.watermark < gapEnd {",
     "if gapEnd > heardThrough, ledger.watermark < gapEnd {", "a source discontinuity is declared an overrun"),
    ("SessionTypes.swift", "guard callTimeout > .zero, callTimeout <= .seconds(86_400) else {",
     "guard callTimeout > .zero else {", "an unbounded callTimeout is accepted"),
    ("TranscriptLedger.swift", "            trimVolatile()\n            return clamped", "            return clamped",
     "accepted words leave stale volatile words behind"),
    ("TranscriptionSession.swift", "        if case .failed = state {\n            ledger.declareGap(upTo: buffer.end)\n", "        if case .failed = state {\n",
     "audio accepted after recognition stopped is left unsettled until finish"),
    ("TranscriptionSession.swift", "        await startTask?.value\n        while let running = pumpTask", "        while let running = pumpTask",
     "finish() during start settles early and the engine writes afterwards"),
    ("TranscriptionSession.swift", "                guard epoch == myEpoch else { continue }\n                await failOver(from: id, cause: FailureCause(call: .feed", "                await failOver(from: id, cause: FailureCause(call: .feed",
     "a cancelled call's failure starts a replacement engine"),
    ("TranscriptionSession.swift", "                if heardByAnyEngine < buffer.evictedThrough { overruns = Saturating.increment(overruns) }\n                ledger.declareGap(upTo: gapEnd)",
     "                overruns = Saturating.increment(overruns)\n                ledger.declareGap(upTo: gapEnd)", "replay audio the failed engine had heard is counted as an overrun"),
    ("TranscriptionSession.swift", "                if heardByAnyEngine < buffer.evictedThrough { overruns = Saturating.increment(overruns) }\n                ledger.declareGap(upTo: gapEnd)",
     "                if heardByAnyEngine < gapEnd { overruns = Saturating.increment(overruns) }\n                ledger.declareGap(upTo: gapEnd)", "a skipped stretch past evicted heard audio is counted as an overrun"),
    ("TranscriptionSession.swift", "                    if heardByAnyEngine < buffer.evictedThrough { overruns = Saturating.increment(overruns) }\n",
     "                    if heardByAnyEngine < oldest { overruns = Saturating.increment(overruns) }\n", "a skipped stretch before the oldest buffered frame is counted as an overrun at failover"),
    ("TranscriptionSession.swift", "                    if heardByAnyEngine < buffer.evictedThrough { overruns = Saturating.increment(overruns) }\n", "",
     "audio evicted before start is not counted as an overrun"),
    ("TranscriptionSession.swift", "                heardByAnyEngine = max(heardByAnyEngine, heardThrough)\n", "",
     "audio an engine heard and then lost at a failover is counted as an overrun"),
    ("TranscriptionSession.swift", "stopRecognition(.cancelled, failure: unresolvedFailure)", "stopRecognition(.cancelled, failure: nil)",
     "a failure whose replacement was starting at cancel() gets no record"),
    ("TranscriptionSession.swift", "where ledger.apply(event, from: engine, heardThrough: heardThrough)",
     "where ledger.apply(event, from: engine, heardThrough: buffer.end)", "over-claims are clamped to buffered, not heard, audio"),
    ("TranscriptionSession.swift", "            Task { await old.cancel() }\n", "", "abandoned streams are never told to cancel"),
    ("TranscriptAuditor.swift", "for (index, token) in tokens.enumerated() where !inBounds(token.range) {",
     "for (index, token) in tokens.enumerated() where false {", "auditor misses tokens outside the audio"),
]


BUILD_TIMEOUT = 900


def builds(root: str) -> bool:
    try:
        result = subprocess.run(["swift", "build", "--build-tests"], cwd=root, capture_output=True, text=True,
                                timeout=BUILD_TIMEOUT)
    except subprocess.TimeoutExpired:
        print(f"     build exceeded {BUILD_TIMEOUT} s")
        return False
    return result.returncode == 0


def process_table():
    """(pid, ppid, command line) for every live process; zombies are skipped, as they hold no
    memory and a kill would always "succeed" on them."""
    out = subprocess.run(["ps", "-axo", "pid=,ppid=,stat=,command="], capture_output=True, text=True).stdout
    rows = []
    for line in out.splitlines():
        parts = line.split(None, 3)
        if len(parts) >= 3 and parts[0].isdigit() and parts[1].isdigit() and not parts[2].startswith("Z"):
            rows.append((int(parts[0]), int(parts[1]), parts[3] if len(parts) > 3 else ""))
    return rows


def run_processes(root: str, pid=None) -> set:
    """Processes started for one run: descendants of pid, plus anything whose command line names the
    scratch copy (xctest runs the bundle by path and outlives swift-test if swift-test dies first)."""
    rows = process_table()
    found = {p for p, _, command in rows if root in command and p != os.getpid()}
    if pid is not None:
        if any(p == pid for p, _, _ in rows):
            found.add(pid)
        children = {}
        for p, parent, _ in rows:
            children.setdefault(parent, []).append(p)
        stack = [pid]
        while stack:
            for child in children.get(stack.pop(), []):
                if child not in found:
                    found.add(child)
                    stack.append(child)
    return found


_libproc = ctypes.CDLL("/usr/lib/libproc.dylib") if sys.platform == "darwin" else None


def footprint(pid: int) -> int:
    """Bytes of memory a process holds, counting compressed and swapped pages (resident size does
    not: the 85 GB runaway showed a few hundred MB resident)."""
    if _libproc is not None:
        info = (ctypes.c_uint64 * 32)()
        if _libproc.proc_pid_rusage(pid, 0, ctypes.byref(info)) == 0:
            return info[9]  # rusage_info_v0.ri_phys_footprint (after the 16-byte uuid and 7 fields)
        return 0
    total = 0
    try:
        with open(f"/proc/{pid}/status") as handle:
            for line in handle:
                if line.startswith(("VmRSS:", "VmSwap:")):
                    total += int(line.split()[1]) * 1024
    except OSError:
        pass
    return total


def kill_run(root: str, pid=None) -> None:
    """SIGKILL every process of a run until none is left."""
    for _ in range(20):
        victims = run_processes(root, pid)
        if pid is not None:
            try:
                os.killpg(pid, signal.SIGKILL)
            except OSError:
                pass
        alive = False
        for victim in victims:
            try:
                os.kill(victim, signal.SIGKILL)
                alive = True
            except OSError:
                pass
        if not alive:
            return
        time.sleep(0.2)


def reap_abandoned_runs() -> None:
    """Kill test processes left by an earlier run of this script that died without cleaning up."""
    marker = os.path.join(tempfile.gettempdir(), SCRATCH_PREFIX)
    for pid, _, command in process_table():
        if pid == os.getpid():
            continue
        for real in (marker, os.path.realpath(tempfile.gettempdir()) + "/" + SCRATCH_PREFIX):
            at = command.find(real)
            if at < 0:
                continue
            owner = command[at + len(real):].split("-", 1)[0]
            if owner.isdigit() and not pid_alive(int(owner)):
                print(f"killing pid {pid} left over from an earlier run (owner {owner} is gone)")
                try:
                    os.kill(pid, signal.SIGKILL)
                except OSError:
                    pass
            break


def pid_alive(pid: int) -> bool:
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True


def run_tests(root: str) -> str:
    """"passed", "failed", "timeout" or "memory". A suite that hangs past the timeout, or grows past
    the memory limit, counts as failing: some mutants make a test wait forever on an engine call
    that never returns, and one lets the replay buffer grow without bound."""
    process = subprocess.Popen(["swift", "test", "--skip-build"], cwd=root, stdout=subprocess.DEVNULL,
                               stderr=subprocess.DEVNULL, start_new_session=True)
    deadline = time.monotonic() + TEST_TIMEOUT
    try:
        while True:
            try:
                code = process.wait(timeout=0.5)
                kill_run(root)  # a passing swift-test can still leave an xctest behind
                return "passed" if code == 0 else "failed"
            except subprocess.TimeoutExpired:
                pass
            used = sum(footprint(p) for p in run_processes(root, process.pid))
            if used > MEM_LIMIT_BYTES:
                print(f"     test run stopped at {used / 1024 ** 3:.1f} GB (limit {MEM_LIMIT_BYTES / 1024 ** 3:.1f} GB)")
                return "memory"
            if time.monotonic() > deadline:
                return "timeout"
    finally:
        # Only signal by pid while swift-test is still ours: once reaped, its pid may be reused.
        kill_run(root, process.pid if process.returncode is None else None)
        process.wait()


def _exit_on_signal(signum, _frame):
    raise SystemExit(128 + signum)  # unwinds through run_tests and main, which kill the test run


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
    for signum in (signal.SIGTERM, signal.SIGHUP, signal.SIGINT):
        signal.signal(signum, _exit_on_signal)
    reap_abandoned_runs()
    survivors = []
    with tempfile.TemporaryDirectory(prefix=f"{SCRATCH_PREFIX}{os.getpid()}-") as scratch:
        root = os.path.join(scratch, "pkg")
        try:
            return mutate(here, root, survivors)
        finally:
            kill_run(root)


def mutate(here: str, root: str, survivors: list) -> int:
    shutil.copytree(here, root, ignore=shutil.ignore_patterns(".build", ".git", ".swiftpm"))
    if not builds(root):
        print("baseline does not build; fix it before mutating")
        return 2
    baseline = run_tests(root)
    if baseline != "passed":
        print(f"baseline tests did not pass ({baseline}); fix them before mutating")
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
        outcome = run_tests(root)
        killed = outcome != "passed"
        with open(path, "w") as handle:
            handle.write(source)
        reason = "" if outcome in ("passed", "failed") else f" ({outcome})"
        print(f"[{index:02d}] {'killed  ' if killed else 'SURVIVED'} {meaning}{reason}")
        if not killed:
            survivors.append(meaning)
    print(f"\n{len(MUTANTS) - len(survivors)} of {len(MUTANTS)} mutants killed")
    return 1 if survivors else 0


if __name__ == "__main__":
    sys.exit(main())
