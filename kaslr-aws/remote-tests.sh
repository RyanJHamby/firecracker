#!/usr/bin/env bash
# Runs on the KVM host. Applies the physical KASLR patches to fresh clones of
# Firecracker and the rust-vmm monorepo (linux-loader), runs the tests that
# need /dev/kvm, collects before/after evidence for the PR, and leaves logs
# plus SUMMARY and EVIDENCE.md in $RESULTS. Writes $RESULTS/DONE when it ends,
# however it ends.
#
# Usage: remote-tests.sh <patches-dir>
# Env:   STAGE=preflight  only check the host, the devtool image, the CI
#                         artifacts and that the patches apply (~5 min)
#        KASLR_EVIDENCE_BOOTS  boots per setting for the evidence (default 20)
#        FROM_FORK=1      test the branches pushed to RyanJHamby's forks instead
#                         of applying the patches
#        STEPS="unittests"  run only some of: integration evidence unittests checkbuild
#        SKIP_SETUP=1, DEVTOOL=..., WORK=...  for dry runs
set -uo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
PATCHES=$(cd "${1:?usage: remote-tests.sh <patches-dir>}" && pwd)
STAGE=${STAGE:-full}
WORK=${WORK:-$HOME/kaslr}
RESULTS=$WORK/results
FC_BASE=18ed16b      # firecracker-microvm/firecracker main, 2026-12-10
RV_BASE=e2a837dd     # rust-vmm/rust-vmm main, 2026-12-10
export KASLR_EVIDENCE_BOOTS=${KASLR_EVIDENCE_BOOTS:-20}
STEPS=${STEPS:-integration evidence unittests checkbuild}
want() { [[ " $STEPS " == *" $1 "* ]]; }

rm -rf "$RESULTS"
mkdir -p "$RESULTS"
: >"$RESULTS/SUMMARY"
fail=0
trap 'echo "$fail" >"$RESULTS/EXIT"; touch "$RESULTS/DONE"' EXIT

note() { echo "$*" | tee -a "$RESULTS/SUMMARY"; }
die() {
    note "FAIL  $*"
    fail=1
    exit 1
}

# step <name> <command...>: run a step, log it, record PASS/FAIL.
step() {
    local name=$1
    shift
    echo "===== $name: $*"
    local start=$SECONDS
    if "$@" > >(tee "$RESULTS/$name.log") 2>&1; then
        note "PASS  $name ($(((SECONDS - start) / 60)) min)"
    else
        note "FAIL  $name ($(((SECONDS - start) / 60)) min), see $name.log"
        fail=1
    fi
}

# shellcheck disable=SC2206  # DEVTOOL may hold a command with arguments.
devtool=(${DEVTOOL:-sudo ./tools/devtool})

# --- Host ---------------------------------------------------------------------
if [[ -z ${SKIP_SETUP:-} ]]; then
    if command -v dnf >/dev/null; then
        sudo dnf install -y -q docker git python3 || die "setup: package install"
    else
        { sudo apt-get update -qq && sudo apt-get install -y -qq docker.io git awscli python3; } ||
            die "setup: package install"
    fi
    sudo systemctl start docker || die "setup: docker start"
    [[ -c /dev/kvm ]] || die "setup: no /dev/kvm (is nested virtualization enabled?)"
    grep -qwE 'vmx|svm' /proc/cpuinfo || die "setup: no vmx/svm flag on the host CPU"
    avail=$(df -BG --output=avail "$HOME" | tail -1 | tr -dc 0-9)
    ((avail >= 40)) || die "setup: only ${avail} GiB free, need 40"
    note "OK    host: kernel $(uname -r), $(nproc) vCPUs, ${avail} GiB free, /dev/kvm present"
fi

# --- Code ---------------------------------------------------------------------
SCRIPT_VERSION=2026-12-11b
gitc() { git -c user.name=kaslr-test -c user.email=kaslr-test@localhost "$@"; }
rm -rf "$WORK/firecracker"
cd "$WORK" || die "setup: cd $WORK"
KASLR_TEST_SRC=tests/integration_tests/functional/test_physical_kaslr.py
if [[ -n ${FROM_FORK:-} ]]; then
    # Test exactly what the PRs contain: the pushed Firecracker branch, whose
    # Cargo.toml already takes linux-loader from the pushed rust-vmm branch.
    git clone -q --branch pvh-physical-kaslr https://github.com/RyanJHamby/firecracker.git firecracker ||
        die "clone RyanJHamby/firecracker pvh-physical-kaslr"
    cd firecracker || exit 1
    note "OK    script $SCRIPT_VERSION, testing the pushed branch: firecracker $(git rev-parse --short HEAD)"
else
    git clone -q https://github.com/firecracker-microvm/firecracker.git || die "clone firecracker"
    cd firecracker || exit 1
    git checkout -q -b pvh-physical-kaslr "$FC_BASE" || die "checkout firecracker $FC_BASE"
    # The monorepo lives inside the Firecracker tree so devtool's container sees it.
    git clone -q https://github.com/rust-vmm/rust-vmm.git build/rust-vmm || die "clone rust-vmm"
    git -C build/rust-vmm checkout -q -b linux-loader-pvh-reloc "$RV_BASE" || die "checkout rust-vmm $RV_BASE"
    gitc -C build/rust-vmm am -q "$PATCHES"/linux-loader-patches/*.patch || die "apply linux-loader patch"
    gitc am -q "$PATCHES"/firecracker-patches/*.patch || die "apply firecracker patches"
    note "OK    script $SCRIPT_VERSION, patches apply: firecracker $(git rev-parse --short HEAD), rust-vmm $(git -C build/rust-vmm rev-parse --short HEAD)"

    # Test-only edits, never pushed: use the in-tree monorepo (and keep it out
    # of Firecracker's workspace).
    sed -i 's#path = "/home/user/rust-vmm/monorepo/#path = "build/rust-vmm/#' Cargo.toml
    sed -i 's#^members = \["src/\*"\]$#members = ["src/*"]\nexclude = ["build/rust-vmm"]#' Cargo.toml
    { [[ $(grep -c 'path = "build/rust-vmm/' Cargo.toml) == 2 ]] && grep -q '^exclude = \["build/rust-vmm"\]' Cargo.toml; } ||
        die "point Cargo.toml at build/rust-vmm"
fi
# Sanity check that this is the code with the persistence-test fix.
[[ $(grep -c '"physical_kaslr": false' src/vmm/src/device_manager/persist.rs src/vmm/src/device_manager/pci_mngr.rs | awk -F: '{s+=$2} END {print s}') == 2 ]] ||
    die "this code lacks the persistence-test fix (stale patches? re-download firecracker-patches/)"
# Test-only: print every KASLR boot's kernel address.
sed -i 's/^        addrs.add(addr)$/        print(f"KASLR kernel at {addr:#x}")\n        addrs.add(addr)/' "$KASLR_TEST_SRC"
grep -q 'KASLR kernel at' "$KASLR_TEST_SRC" || die "add address print to $KASLR_TEST_SRC"
cp "$HERE/test_kaslr_evidence.py" tests/integration_tests/functional/ || die "copy evidence test"

# --- Devtool image and CI artifacts ---------------------------------------------
step artifacts "${devtool[@]}" -y ensure_current_artifacts
if [[ -z ${SKIP_SETUP:-} ]]; then
    art=$(cat build/current_artifacts 2>/dev/null)
    relocatable=$(find "$art" -maxdepth 1 \( -name 'vmlinux-6.1[2-9]*' -o -name 'vmlinux-[7-9].*' \) -printf '%f ' 2>/dev/null)
    [[ -n $relocatable ]] || die "artifacts: no 6.12+ guest kernel in $art, so the KASLR boot tests would skip"
    note "OK    relocatable guest kernels: $relocatable"
fi
if [[ $STAGE == preflight ]]; then
    # shellcheck disable=SC2016  # literal ${ in the sed pattern
    img="$(sed -n 's/^DEVCTR_IMAGE_NO_TAG="\(.*\)"$/\1/p' tools/devtool):$(sed -n 's/^DEVCTR_IMAGE_TAG=\${DEVCTR_IMAGE_TAG:-\(.*\)}$/\1/p; s/^DEVCTR_IMAGE_TAG="\(.*\)"$/\1/p' tools/devtool | head -1)"
    step devctr sudo docker pull -q "$img"
    note "----  preflight: $([[ $fail == 0 ]] && echo PASS || echo FAIL)"
    exit "$fail"
fi

# --- Tests --------------------------------------------------------------------
want integration && step integration "${devtool[@]}" -y test -- -s \
    integration_tests/functional/test_physical_kaslr.py \
    integration_tests/functional/test_api.py
# Steps after the first can skip the build, but only if a build happened.
nobuild=()
want integration && nobuild=(--no-build)
want evidence && step evidence "${devtool[@]}" -y test ${nobuild[@]+"${nobuild[@]}"} -- -s \
    integration_tests/functional/test_kaslr_evidence.py
want evidence && nobuild=(--no-build)
want unittests && step unittests "${devtool[@]}" -y test ${nobuild[@]+"${nobuild[@]}"} -- integration_tests/build/test_unittests.py
want checkbuild && step checkbuild "${devtool[@]}" -y checkbuild --all

# --- Report -------------------------------------------------------------------
if want integration; then
    grep -ho "KASLR kernel at 0x[0-9a-f]*" "$RESULTS/integration.log" | sort | uniq -c >"$RESULTS/addresses.txt"
    note "----  kernel addresses in test_physical_kaslr (count, address):"
    sed 's/^/      /' "$RESULTS/addresses.txt" | tee -a "$RESULTS/SUMMARY"
    [[ -s $RESULTS/addresses.txt ]] || note "WARN  no addresses printed (test skipped or failed early?)"
fi

if want evidence; then
    if python3 "$HERE/summarize_evidence.py" "$RESULTS/evidence.log" >"$RESULTS/EVIDENCE.md"; then
        note "PASS  evidence matches the PR's claims, see EVIDENCE.md"
    else
        note "FAIL  evidence, see EVIDENCE.md"
        fail=1
    fi
    sed 's/^/      /' "$RESULTS/EVIDENCE.md" | tee -a "$RESULTS/SUMMARY"
fi

if [[ -f $RESULTS/unittests.log ]] && grep -q "FAILED" "$RESULTS/unittests.log"; then
    note "----  failing unit tests:"
    grep -oE "test [A-Za-z0-9_:]+ \.\.\. FAILED|^ *'?    [a-z_]+::[A-Za-z0-9_:]+" "$RESULTS/unittests.log" |
        sort -u | head -30 | sed 's/^/      /' | tee -a "$RESULTS/SUMMARY"
fi

cp -r test_results "$RESULTS/" 2>/dev/null || true
note "----  overall: $([[ $fail == 0 ]] && echo PASS || echo FAIL)"
exit "$fail"
