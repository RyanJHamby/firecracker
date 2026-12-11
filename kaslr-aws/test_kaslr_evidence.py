# Copyright 2026 Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: Apache-2.0
"""Before/after evidence for the physical KASLR pull request. Not part of the PR.

Boots each relocatable guest kernel N times with physical_kaslr off and N times
with it on, and prints one EVIDENCE line per boot with the kernel's guest
physical address (from /proc/iomem) and the guest boot time (from the boot
timer device, the same measurement as test_boottime.py).
"""

import os
import platform
import re

import pytest

from framework.kvm import BASE_BOOT_ARGS
from framework.vm_backend import VM_BACKEND_KVM, pin_vm_backend

pytestmark = [
    pytest.mark.skipif(platform.machine() != "x86_64", reason="x86_64 only"),
    pin_vm_backend(VM_BACKEND_KVM),
]

BOOTS = int(os.environ.get("KASLR_EVIDENCE_BOOTS", "20"))
MEM_SIZE_MIB = 1024
BOOT_ARGS = BASE_BOOT_ARGS + " 8250.nr_uarts=0 i8042.nopnp init=/usr/local/bin/init"
BOOT_TIME_RE = r"Guest-boot-time =\s+(\d+) us"


def boot_once(microvm_factory, guest_kernel, rootfs, physical_kaslr):
    """Boot once; return (kernel address, boot time in us)."""
    vm = microvm_factory.build(guest_kernel, rootfs, monitor_memory=False)
    vm.jailer.extra_args.update({"boot-timer": None})
    vm.spawn()
    vm.basic_config(vcpu_count=2, mem_size_mib=MEM_SIZE_MIB, boot_args=BOOT_ARGS)
    vm.api.boot.put(
        kernel_image_path=vm.get_jailed_resource(vm.kernel_file),
        boot_args=vm.boot_args,
        physical_kaslr=physical_kaslr,
    )
    vm.add_net_iface()
    vm.start()
    iomem = vm.ssh.check_output("grep 'Kernel code' /proc/iomem").stdout
    addr = int(iomem.strip().split("-")[0], 16)
    found = re.findall(BOOT_TIME_RE, vm.log_data)
    boot_us = int(found[0]) if found else -1
    vm.kill()
    return addr, boot_us


@pytest.mark.serial
def test_kaslr_evidence(microvm_factory, guest_kernel, rootfs):
    """Print kernel addresses and boot times with physical KASLR off and on."""
    version = tuple(int(p) for p in guest_kernel.version.split(".")[:2])
    if version < (6, 12):
        pytest.skip("The guest kernel cannot be relocated")
    for physical_kaslr in (False, True):
        for i in range(BOOTS):
            addr, boot_us = boot_once(
                microvm_factory, guest_kernel, rootfs, physical_kaslr
            )
            print(
                f"EVIDENCE kernel={guest_kernel.version} "
                f"kaslr={'on' if physical_kaslr else 'off'} boot={i} "
                f"addr={addr:#x} boot_us={boot_us}",
                flush=True,
            )
