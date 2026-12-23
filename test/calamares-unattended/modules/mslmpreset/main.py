#!/usr/bin/env python3
# TEST ONLY, UNTESTED. Calamares job module: fills the globalstorage values the removed GUI pages would have set,
# from /tmp/mslm-unattended.json written by run.sh (the disk it prepared). Key names were read from the Calamares
# fstab, bootloader and mount modules (calamares master) and are not checked against the Calamares build in the ISO.
import json
import libcalamares

CONF = "/tmp/mslm-unattended.json"

def pretty_name():
    return "MSLM test: preset globalstorage from the prepared disk"

def run():
    try:
        c = json.load(open(CONF))
    except Exception as e:
        return ("MSLM test preset", "cannot read %s: %s" % (CONF, e))
    gs = libcalamares.globalstorage
    gs.insert("partitions", c["partitions"])
    if c.get("firmware") == "bios":
        gs.insert("bootLoader", {"installPath": c["disk"]})
    else:
        gs.insert("efiSystemPartition", "/boot/efi")
    gs.insert("localeConf", {"LANG": "en_US.UTF-8"})
    libcalamares.utils.debug("MSLM test preset: %d partitions, firmware %s" % (len(c["partitions"]), c.get("firmware")))
    return None
