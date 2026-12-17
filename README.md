# macos-usb-audit

One bash script that collects evidence from one macOS 13+ Mac about removable
media and USB devices, and the history of mounted volumes. It is read-only on
the target, uses no network, and collects metadata only. It does not read file
contents on any volume.

Status: not tested on a real Mac (static checks and synthetic fixtures only).
The unified log wording can vary between macOS versions.

## Files

    macos-usb-audit.sh            the script
    conf/usb-audit.conf.example   example configuration (placeholder values)
    fixtures/                     synthetic command output with fake data
    samples/sample-report.txt     sample report made from the fixtures
    tests/fixture.bats            fixture tests
    tests/stubs/                  stubs of macOS commands for the tests on Linux
    runbook.txt                   runbook

## Usage

    sudo ./macos-usb-audit.sh --output-dir /Volumes/EVIDENCE --config conf/usb-audit.conf.example

Run `./macos-usb-audit.sh --help` for all options.

Each run writes one folder `<CASE_ID>_<host>_<UTC stamp>/`:

    report.txt           header, parameters, summary, merged timeline, unread sources, caveats
    raw/                 the raw exports, one file for each source
    manifest-sha256.txt  the SHA-256 of the report, the collection log and each raw export
    collection-log.txt   the chain-of-custody log

Sources: the unified log (USB attach and detach, disk mount and unmount),
`system_profiler` SPUSBDataType and SPThunderboltDataType, `diskutil list -plist`
and `diskutil info`, and the volume list in /Volumes.

Exit codes: 0 completed, 1 not root, 2 bad input or refused output folder,
3 redaction failed (the unredacted raw file is removed).

## Checks

    shellcheck -S warning macos-usb-audit.sh tests/stubs/*
    bash -n macos-usb-audit.sh
    bats tests/fixture.bats

Licence: MIT. See LICENSE.
