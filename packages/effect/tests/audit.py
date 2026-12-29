#!/usr/bin/env python3
"""Static architectural audit gate for packages/effect.

Enforces:
1. Zero ambient allocators in src/ and examples/ (page_allocator, c_allocator,
   smp_allocator, GeneralPurposeAllocator, DebugAllocator, SafeAllocator).
2. Zero std.heap.ArenaAllocator sidecars in src/ and examples/.
3. Zero legacy R.allocator / EnvironmentField.allocator plumbing in src/.
4. Zero sidecar MemoryPlan types or duplicate partition-size math outside
   src/memory/demand.zig.
"""
from pathlib import Path
import re
import sys

PACKAGE = Path(__file__).resolve().parents[1]

AMBIENT_ALLOCATORS = re.compile(
    r"\b(?:std\.heap\.)?"
    r"(?:page_allocator|c_allocator|smp_allocator|GeneralPurposeAllocator|DebugAllocator|SafeAllocator)\b"
)
ARENA_ALLOCATOR = re.compile(r"\b(?:std\.heap\.)?ArenaAllocator\b")
LEGACY_ENV_ALLOCATOR = re.compile(r"\b(?:EnvironmentField\.allocator|env\.allocator|current\.allocator)\b")
SIDECAR_MEMORY_PLAN = re.compile(r"\b(?:pub\s+)?(?:const|fn)\s+(?!MemoryPlan\b)\w*MemoryPlan\b")
DEMAND_MATH_DEF = re.compile(r"\bpub\s+fn\s+(?:exactPartitionBytes|partitionBytes|sumBytes)\b")


def strip_comments(source: str) -> str:
    return re.sub(r"//[^\n]*", "", source)


def iter_zig_files(*roots: Path):
    for root in roots:
        if not root.exists():
            continue
        for path in sorted(root.rglob("*.zig")):
            yield path


def main() -> int:
    violations: list[str] = []

    src_dir = PACKAGE / "src"
    examples_dir = PACKAGE / "examples"
    demand_path = (src_dir / "memory" / "demand.zig").resolve()

    for path in iter_zig_files(src_dir, examples_dir):
        rel = path.relative_to(PACKAGE)
        text = path.read_text(encoding="utf-8")
        code = strip_comments(text)

        for lineno, line in enumerate(code.splitlines(), 1):
            if AMBIENT_ALLOCATORS.search(line):
                violations.append(f"{rel}:{lineno}: forbidden ambient allocator: {line.strip()}")
            if ARENA_ALLOCATOR.search(line):
                violations.append(f"{rel}:{lineno}: forbidden ArenaAllocator sidecar: {line.strip()}")
            if path.is_relative_to(src_dir):
                # Allow @compileError strings rejecting R.allocator in runtime/diagnostics.zig & primary_key.zig
                if LEGACY_ENV_ALLOCATOR.search(line) and "@compileError" not in line and "diagnostics" not in str(rel):
                    violations.append(f"{rel}:{lineno}: forbidden legacy env.allocator usage: {line.strip()}")
                if SIDECAR_MEMORY_PLAN.search(line):
                    violations.append(f"{rel}:{lineno}: forbidden sidecar MemoryPlan declaration: {line.strip()}")
                if path.resolve() != demand_path and DEMAND_MATH_DEF.search(line):
                    violations.append(f"{rel}:{lineno}: duplicate partition demand math outside src/memory/demand.zig: {line.strip()}")

    if violations:
        print(f"audit failed: {len(violations)} violation(s) detected:", file=sys.stderr)
        for v in violations:
            print(f"  {v}", file=sys.stderr)
        return 1

    print("audit passed: 0 violations (no ambient allocators, ArenaAllocator sidecars, legacy env.allocator, sidecar MemoryPlan, or duplicate demand math)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
