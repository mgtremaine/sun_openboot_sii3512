# sun_openboot_sii3512
Sun Openboot 3.x Fcode driver for the Silicon Image 3512 based PCI to Sata cards.

Tested on an Ultra 5 (OpenBoot 3.31) with a card carrying the Mac (WiebeTech) ROM.
SATA disks work. CD-ROM (ATAPI) support is untested.

## Build

With `toke` from fcode-utils:

    toke -o sii3512.fc sii3512.fth

## Install

Put `sii3512.fc` on a TFTP server. It is loaded at every reset, so the server must
be reachable. Add to NVRAMRC (`nvedit`, then `nvstore`), with your own addresses
and card path (see `show-devs`):

    probe-all
    cd /pci@1f,0/pci@1/WiebeSATA3512@2
    load net:<TFTP_IP>,sii3512.fc,<SUN_IP>,<GATEWAY_IP>
    load-base 1 byte-load
    device-end
    devalias sata /pci@1f,0/pci@1/sii3512@2
    install-console
    banner

Then:

    ok setenv use-nvramrc? true
    ok reset-all

## Booting Solaris 9

    ok boot sata:a

- Boot the controller node, not `disk@0,0`: Solaris cannot boot through the child node.
- Boots from port 0 only.
- Partition offsets are ignored, so the root slice must start at cylinder 0.
- Solaris needs its own `sii3512` driver (not in this repo), `forceload: drv/sii3512`
  in `/etc/system`, and a boot block (`installboot`) on the root slice.

## Limits

- PIO only, so loading from the disk at `ok` is slow.
- 28-bit LBA: the first 128 GiB of the disk.

## Throughput under Solaris 9

For the Solaris driver, not this Fcode. Sequential `dd` on an Ultra 5 with a
PNY CS900 500GB SSD, in MB/s:

| Test                    | PIO | DMA |
|-------------------------|----:|----:|
| Raw read, 1 MB blocks   | 2.3 |  60 |
| Raw write, 1 MB blocks  | 3.5 |  37 |
| Filesystem read         | 2.2 |  29 |
| Filesystem write        | 3.3 |  18 |
