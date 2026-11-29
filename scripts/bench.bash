#!/usr/bin/env bash
set -euo pipefail

# Reproducible, isolated local latency benchmark for gos.
# Runs entirely inside a temporary directory with a scrubbed environment and
# never touches the host's Go installation, cache, or network.
#
# Usage: bash scripts/bench.bash [--runs N]

runs=15
while [ "$#" -gt 0 ]; do
  case "$1" in
    --runs)
      if [ "$#" -lt 2 ]; then
        echo "Usage: scripts/bench.bash [--runs N]" >&2
        exit 2
      fi
      runs="$2"
      shift 2
      ;;
    *)
      echo "Usage: scripts/bench.bash [--runs N]" >&2
      exit 2
      ;;
  esac
done

case "$runs" in
  '' | *[!0-9]*)
    echo "Error: --runs must be a positive integer." >&2
    exit 2
    ;;
esac
if [ "$((10#$runs))" -lt 1 ]; then
  echo "Error: --runs must be a positive integer." >&2
  exit 2
fi
runs=$((10#$runs))

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
gos_script="${repo_root}/gos.sh"
bash_bin="${BASH:-bash}"

if ! command -v python3 >/dev/null 2>&1; then
  echo "Error: python3 is required to run scripts/bench.bash." >&2
  exit 1
fi

python3 - "$gos_script" "$runs" "$bash_bin" <<'PY'
import datetime
import os
import platform
import shlex
import statistics
import subprocess
import sys
import tempfile
import time

gos = sys.argv[1]
runs = int(sys.argv[2])
bash_bin = sys.argv[3]

bash_ver = subprocess.check_output([bash_bin, "--version"], text=True).splitlines()[0]
uname_s = platform.system()
uname_m = platform.machine()
today = datetime.date.today().isoformat()

go_os = {"Darwin": "darwin", "Linux": "linux", "FreeBSD": "freebsd"}.get(uname_s, "linux")
go_arch = {"arm64": "arm64", "aarch64": "arm64", "x86_64": "amd64", "AMD64": "amd64"}.get(uname_m, "amd64")

with tempfile.TemporaryDirectory() as d:
    home_dir = os.path.join(d, "home")
    install_dir = os.path.join(d, "go")
    versions_dir = os.path.join(d, "versions")
    cache_dir = os.path.join(d, "cache")
    gos_bin_dir = os.path.join(d, "gos-bin")
    os.makedirs(home_dir)
    os.makedirs(cache_dir)
    os.makedirs(gos_bin_dir)
    os.symlink(gos, os.path.join(gos_bin_dir, "gos"))

    for ver in ("1.24.1", "1.25.1"):
        bin_dir = os.path.join(versions_dir, f"go{ver}", "bin")
        os.makedirs(bin_dir)
        go_bin = os.path.join(bin_dir, "go")
        with open(go_bin, "w", encoding="utf-8") as f:
            f.write(f"#!/bin/sh\necho 'go version go{ver} {go_os}/{go_arch}'\n")
        os.chmod(go_bin, 0o755)
    os.symlink(os.path.join(versions_dir, "go1.24.1"), install_dir)
    for i in range(5):
        with open(os.path.join(cache_dir, f"go1.24.{i}.{go_os}-{go_arch}.tar.gz"), "wb") as f:
            f.write(b"x" * 1024)

    proj = os.path.join(d, "proj")
    os.makedirs(proj)
    with open(os.path.join(proj, ".go-version"), "w", encoding="utf-8") as f:
        f.write("1.24.1\n")

    # Scrub host GOS_*, GO*, and XDG_* variables for true isolation.
    env = {
        k: v
        for k, v in os.environ.items()
        if not k.startswith(("GOS_", "GO", "XDG_"))
    }
    env.update(
        {
            "HOME": home_dir,
            "GOS_INSTALL_DIR": install_dir,
            "GOS_VERSIONS_DIR": versions_dir,
            "GOS_CACHE_DIR": cache_dir,
            "NO_COLOR": "1",
            "PATH": f"{gos_bin_dir}:{install_dir}/bin:" + env.get("PATH", ""),
        }
    )

    def run_bench(args):
        subprocess.run(
            [bash_bin, gos, *args],
            cwd=proj,
            env=env,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            check=True,
        )
        samples = []
        for _ in range(runs):
            t0 = time.perf_counter()
            subprocess.run(
                [bash_bin, gos, *args],
                cwd=proj,
                env=env,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                check=True,
            )
            samples.append((time.perf_counter() - t0) * 1000.0)
        return statistics.median(samples), statistics.mean(samples)

    def run_switch():
        samples = []
        for i in range(runs):
            ver = "1.25.1" if i % 2 == 0 else "1.24.1"
            t0 = time.perf_counter()
            subprocess.run(
                [bash_bin, gos, "install", ver],
                cwd=proj,
                env=env,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                check=True,
            )
            samples.append((time.perf_counter() - t0) * 1000.0)
        return statistics.median(samples), statistics.mean(samples)

    def run_prompt_hook(num_lines):
        mod_dir = os.path.join(d, f"mod-{num_lines}")
        os.makedirs(mod_dir, exist_ok=True)
        with open(os.path.join(mod_dir, "go.mod"), "w", encoding="utf-8") as f:
            f.write("module example.com/bench\n\ngo 1.24.1\n\nrequire (\n")
            for idx in range(num_lines):
                f.write(f"\texample.com/pkg{idx} v1.0.0\n")
            f.write(")\n")
        hook = subprocess.check_output(
            [bash_bin, gos, "env", "--auto"], env=env, text=True
        )
        # Use bash's built-in TIMEFORMAT/time over batches (zero python startup bias)
        # across `runs` trials to compute a true median and mean per warm prompt.
        batch = 5
        quoted_dir = shlex.quote(mod_dir)
        script = (
            "set -euo pipefail\n"
            + hook
            + "\ndeclare -F __gos_auto_switch >/dev/null\n"
            + f"cd -- {quoted_dir}\n"
            + "__gos_auto_switch\n"
            + '[ "${GOS_AUTO_STATE:-}" = "switched" ]\n'
            + "TIMEFORMAT='%3R'\n"
            + f"for ((_t=0; _t<{runs}; _t++)); do\n"
            + f"  {{ time for ((_i=0; _i<{batch}; _i++)); do __gos_auto_switch; done; }} 2>&1\n"
            + "done\n"
        )
        out = subprocess.check_output([bash_bin, "-c", script], env=env, text=True)
        samples = [float(line.strip()) * 1000.0 / batch for line in out.splitlines() if line.strip()]
        return statistics.median(samples), statistics.mean(samples)

    rows = [
        ("`gos version`", *run_bench(["version"])),
        ("`gos __project-version`", *run_bench(["__project-version"])),
        ("`gos current`", *run_bench(["current"])),
        ("`gos status`", *run_bench(["status"])),
        ("`gos status --json`", *run_bench(["status", "--json"])),
        ("`gos install <installed>` (side-by-side switch)", *run_switch()),
        ("Warm `gos env --auto` prompt (`go.mod` 10 lines)", *run_prompt_hook(10)),
        ("Warm `gos env --auto` prompt (`go.mod` 500 lines)", *run_prompt_hook(500)),
        ("Warm `gos env --auto` prompt (`go.mod` 1,000 lines)", *run_prompt_hook(1000)),
    ]

    print(f"Benchmark date: {today}")
    print(f"Environment: {uname_s} ({uname_m}), {bash_ver}, {runs} runs per command")
    print()
    print("| Operation | Median | Mean |")
    print("|---|---:|---:|")
    for label, med, mean in rows:
        print(f"| {label} | {med:.1f} ms | {mean:.1f} ms |")
PY
