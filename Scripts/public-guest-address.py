#!/usr/bin/env python3
"""Wait for the provisioning VM's temporary SSH listener on its NAT network."""
import ipaddress
from pathlib import Path
import re
import subprocess
import sys
import time


def mac_address(text):
    return bytes(int(part, 16) for part in text.split(":"))


def guest_address(expected):
    try:
        leases = Path("/var/db/dhcpd_leases").read_text()
    except (FileNotFoundError, PermissionError):
        leases = ""
    for lease in reversed(re.findall(r"\{(.*?)\}", leases, re.S)):
        key = re.search(r"hw_address=1,([a-fA-F0-9:]+)", lease)
        address = re.search(r"ip_address=([0-9.]+)", lease)
        if key and address and mac_address(key[1]) == expected:
            return address[1]

    # Some macOS configurations expose the VM only in the bridge's ARP table.
    table = subprocess.run(["/usr/sbin/arp", "-an"], capture_output=True, text=True, check=True)
    for line in table.stdout.splitlines():
        entry = re.search(r"\(([0-9.]+)\) at ([0-9a-f:]+) on bridge\d+", line)
        if entry and mac_address(entry[2]) == expected:
            return entry[1]


expected = mac_address(Path(sys.argv[1]).read_text().strip())
deadline = time.monotonic() + 480
while time.monotonic() < deadline:
    address = guest_address(expected)
    if address and ipaddress.IPv4Address(address).is_private:
        probe = subprocess.run(["/usr/bin/nc", "-G", "2", "-z", address, "22"], capture_output=True)
        if probe.returncode == 0:
            print(address)
            sys.exit(0)
    time.sleep(3)
sys.exit("The provisioning guest did not start SSH within eight minutes.")
