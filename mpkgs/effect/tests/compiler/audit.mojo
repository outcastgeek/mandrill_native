"""Compile-only visibility audit; never execute its fixture or object output."""

from std.subprocess import run
from run import command, quote


def main() raises:
    # Resolve the checkout root from either the repository or package task cwd.
    var root = String(run('printf %s "$(git rev-parse --show-toplevel)"'))
    var directory = String(
        run('printf %s "$(mktemp -d /tmp/effect-audit.XXXXXXXX)"')
    )
    try:
        var source = (
            root + "/mpkgs/effect/tests/compiler/audit/ownership_exposure.mojo"
        )
        var manifest = root + "/mpkgs/effect/pixi.toml"
        _ = command(
            "pixi run --manifest-path "
            + quote(manifest)
            + " mojo build --num-threads 1 -O1 --emit object -I "
            + quote(root + "/dist/mojo")
            + " "
            + quote(source)
            + " -o "
            + quote(directory + "/ownership_exposure.o")
        )
        print(
            "VISIBLE: underscored declarations and read-only ownership fields"
        )
        print(
            "Underscores are an API convention; this does not establish"
            " enforced privacy"
        )
    finally:
        _ = command("rm -rf " + quote(directory))
