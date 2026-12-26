\
\ FCode Driver for Silicon Image SiI3512 (PCI-to-SATA) Controller
\ Two-level device tree: parent SATA controller + child disk nodes
\ Compatible with OpenBoot 3.31 on Sun Ultra 5/10
\
\ Device tree:
\   sii3512@X            parent  device_type="ide"
\     disk@0,0           child   SATA port 0
\     disk@1,0           child   SATA port 1
\
\ Unit address: device# (0=port0, 1=port1), LUN (always 0)
\ SATA: one device per port, no master/slave
\
\ Hardware: Uses legacy I/O BARs (BAR0-3) for ATA taskfile PIO,
\           BA5 Indirect Access (PCI config 0xC0/0xC4) for SATA PHY.
\

fcode-version2

hex

\ ================================================================
\ Sign-extension protection for 3.x PROMs (64-bit cells)
\ 3.x interpreter sign-extends bit[31] to bit[63].
\ Clip all bitwise/shift results to 32 bits.
\ (Pattern from Sun's HME FCode driver)
\ ================================================================
ff ff ff ff bljoin constant num-32
: x-num ( n -- l ) num-32 and ;
: and  ( a b -- n ) and    x-num ;
: or   ( a b -- n ) or     x-num ;
: lshift ( x n -- x' ) lshift x-num ;
: rshift ( x n -- x' ) rshift x-num ;

\ ================================================================
\ Constants
\ ================================================================

\ PCI Device/Vendor IDs
1095 constant sii-vendor-id       \ Silicon Image
3512 constant sii-device-id       \ SiI3512

\ PCI Configuration register offsets
4  constant cfg-cmd               \ PCI Command Register
10 constant cfg-bar0              \ Ch0 Command Block BAR
14 constant cfg-bar1              \ Ch0 Control Block BAR
18 constant cfg-bar2              \ Ch1 Command Block BAR
1c constant cfg-bar3              \ Ch1 Control Block BAR
20 constant cfg-bar4              \ Bus Master DMA BAR

\ PCI phys.hi space types
01000000 constant io-space-ss     \ I/O space

\ BAR region sizes (bytes, hex)
8   constant /bar0                \ Ch0 command block
4   constant /bar1                \ Ch0 control block
8   constant /bar2                \ Ch1 command block
4   constant /bar3                \ Ch1 control block
10  constant /bar4                \ Bus Master DMA

\ ATA Register offsets from command block BAR
0 constant ata-data
1 constant ata-error              \ read
1 constant ata-features           \ write
2 constant ata-sector-count
3 constant ata-lba-low
4 constant ata-lba-mid
5 constant ata-lba-high
6 constant ata-device
7 constant ata-status             \ read
7 constant ata-command            \ write

\ Device Control register offset within control block BAR
2 constant ata-devctl

\ ATA Commands
20 constant ata-read-pio
30 constant ata-write-pio
ec constant ata-cmd-identify

\ ATA Status bits
80 constant ata-bsy
40 constant ata-drdy
08 constant ata-drq
01 constant ata-err
20 constant ata-df

\ SATA register offsets within BAR5
100 constant sata-scontrol0       \ Ch0 SControl
104 constant sata-sstatus0        \ Ch0 SStatus
180 constant sata-scontrol1       \ Ch1 SControl
184 constant sata-sstatus1        \ Ch1 SStatus
48  constant sata-syscfg          \ System Configuration Status
a0  constant sata-tfcfg0          \ Ch0 Task File Config + Status
e0  constant sata-tfcfg1          \ Ch1 Task File Config + Status

\ Timing and size constants
200 constant sector-size          \ 512 bytes
d# 10000 constant pio-timeout     \ Poll iterations
8000 constant max-xfer-size       \ 32KB max transfer

\ ================================================================
\ Parent instance variables
\ ================================================================
0 instance value bar0             \ Ch0 Command Block mapped addr (I/O)
0 instance value bar1             \ Ch0 Control Block mapped addr (I/O)
0 instance value bar2             \ Ch1 Command Block mapped addr (I/O)
0 instance value bar3             \ Ch1 Control Block mapped addr (I/O)
0 instance value bar4             \ Bus Master DMA mapped addr (I/O)
0 instance value current-channel  \ 0=port0, 1=port1

\ Device presence bitmask — global value, persists across opens
\ bit0=port0, bit1=port1
0 value present

\ ================================================================
\ Low-level hardware helpers
\ ================================================================

\ Get channel's command block base address
: cmd-base ( -- addr )
   current-channel 0= if bar0 else bar2 then
;

\ Get channel's control block base address
: ctl-base ( -- addr )
   current-channel 0= if bar1 else bar3 then
;

\ Select device on current channel (SATA: always device 0)
: select-device ( device -- )
   drop                            \ SATA ignores device#
   e0 cmd-base ata-device + rb!    \ LBA mode, device 0
   1 ms
;

\ Wait for device ready (BSY=0, DRDY=1)
: wait-ready ( timeout -- ok? )
   begin
      1- dup 0>
   while
      cmd-base ata-status + rb@
      dup ata-bsy and 0=
      swap ata-drdy and 0<> and
      if drop true exit then
      d# 10 ms
   repeat
   drop false
;

\ Give the drive 400 ns to update its status: one alternate status read
: settle ( -- ) ctl-base ata-devctl + rb@ drop ;

\ Wait for DRQ (BSY=0, DRQ=1).  Gives up at once if the command failed.
: wait-drq ( timeout -- ok? )
   settle
   begin
      1- dup 0>
   while
      cmd-base ata-status + rb@
      dup ata-bsy and 0= if
         dup ata-err and if 2drop false exit then
         ata-drq and if drop true exit then
      else
         drop
      then
      d# 10 ms
   repeat
   drop false
;

\ Wait for a command to finish: BSY=0 with neither ERR nor DF
: command-done? ( -- ok? )
   settle
   d# 10000
   begin
      cmd-base ata-status + rb@
      dup ata-bsy and 0= if
         ata-err ata-df or and 0= nip exit
      then
      drop 1 ms
      1- dup 0=
   until
   drop false
;

\ ================================================================
\ BA5 Indirect Access (PCI config 0xC0/0xC4)
\ Eliminates BAR5 memory mapping — uses PCI config space instead.
\ SiI3512 datasheet p.44: set config reg 0x40 bit 1 to enable,
\ then write BAR5 offset to 0xC0 and read/write data at 0xC4.
\ Cannot access offsets 0x00-0x1C and 0x80-0x8C (use BAR0-3).
\ ================================================================

\ Enable BA5 indirect access
: enable-ba5-indirect ( -- )
   40 my-space + " config-l@" $call-parent
   2 or
   40 my-space + " config-l!" $call-parent
;

\ Read a BAR5 register via indirect access
: ba5@ ( offset -- value )
   c0 my-space + " config-l!" $call-parent
   c4 my-space + " config-l@" $call-parent
;

\ Write a BAR5 register via indirect access
: ba5! ( value offset -- )
   c0 my-space + " config-l!" $call-parent
   c4 my-space + " config-l!" $call-parent
;

\ ================================================================
\ SATA PHY helpers (via BA5 indirect)
\ ================================================================

\ Read SATA SStatus register for current channel
: sata-sstatus@ ( -- value )
   current-channel 0= if sata-sstatus0 else sata-sstatus1 then
   ba5@
;

\ Check if SATA link is established (DET field bits[3:0] = 3)
: sata-link? ( -- flag )
   sata-sstatus@ f and 3 =
;

\ Issue COMRESET on current channel via SControl
: sata-comreset ( -- )
   current-channel 0= if sata-scontrol0 else sata-scontrol1 then
   dup 11 swap ba5!               \ DET=1 (COMRESET), SPD=1 (limit Gen1)
   d# 10 ms                       \ Hold COMRESET for 10ms
   10 swap ba5!                    \ DET=0 (normal), SPD=1 (Gen1)
   d# 200 ms                      \ Wait for PHY to establish link
;

\ Reset channel via Task File Configuration + Status register
: sata-channel-reset ( -- )
   current-channel 0= if sata-tfcfg0 else sata-tfcfg1 then
   dup ba5@                        ( offset value )
   4 or over ba5!                  \ Set Channel Rst (bit 2)
   d# 10 ms
   dup ba5@                        ( offset value )
   4 invert and swap ba5!          \ Clear Channel Rst
   d# 50 ms
;

\ ================================================================
\ LBA28 register setup
\ ================================================================

\ 28-bit commands reach blocks 0 to fffffffe (128 GiB), 1 to 100 at a time.
\ Anything else is refused: truncating it would hit the wrong blocks.
: lba28-ok? ( lba count -- ok? )
   dup 1 101 within 0= if 2drop false exit then
   over fffffff u< 0= if 2drop false exit then
   + fffffff u<=
;

\ Program LBA28 registers and device/head select
: setup-lba ( buf lba count -- buf count )
   dup cmd-base ata-sector-count + rb!
   over ff and cmd-base ata-lba-low + rb!
   over 8 rshift ff and cmd-base ata-lba-mid + rb!
   over 10 rshift ff and cmd-base ata-lba-high + rb!
   swap 18 rshift 0f and
   e0 or                           \ LBA mode, device 0 (SATA)
   cmd-base ata-device + rb!
;

\ ================================================================
\ PIO sector read/write
\ ================================================================

\ Read sectors via PIO into caller's buffer
: read-sectors-pio ( buf lba count -- actual )
   2dup lba28-ok? 0= if 2drop drop 0 exit then
   0 select-device
   d# 1000 wait-ready 0= if 2drop drop 0 exit then
   setup-lba                                       ( buf count )
   ata-read-pio cmd-base ata-command + rb!
   dup 0 do                                        \ outer: each sector
      pio-timeout wait-drq 0= if 2drop i unloop exit then
      100 0 do                                     \ inner: 256 words
         cmd-base ata-data + rw@
         2 pick j sector-size * + i 2* + w!
      loop
   loop
   nip
;

\ Write sectors via PIO from caller's buffer
: write-sectors-pio ( buf lba count -- actual )
   2dup lba28-ok? 0= if 2drop drop 0 exit then
   0 select-device
   d# 1000 wait-ready 0= if 2drop drop 0 exit then
   setup-lba                                       ( buf count )
   ata-write-pio cmd-base ata-command + rb!
   dup 0 do                                        \ outer: each sector
      pio-timeout wait-drq 0= if 2drop i unloop exit then
      100 0 do                                     \ inner: 256 words
         over j sector-size * + i 2* + w@
         cmd-base ata-data + rw!
      loop
   loop
   command-done? 0= if drop 0 then
   nip
;

\ ================================================================
\ Device detection
\ ================================================================

\ Probe one SATA port for a connected device
: probe-channel ( channel# -- )
   to current-channel
   0 select-device                 \ SATA: always device 0
   sata-comreset                   \ Issue COMRESET
   sata-link? if                   \ Check if device responded
      d# 1000 wait-ready if        \ Wait for device to become ready
         present 1 current-channel lshift or to present
      then
   then
;

\ ================================================================
\ PCI BAR mapping
\ ================================================================

: map-bars ( -- )
   \ I/O BARs only (BAR0-4) — BAR5 accessed via BA5 indirect
   0 0 my-space io-space-ss or cfg-bar0 or /bar0
      " map-in" $call-parent to bar0
   0 0 my-space io-space-ss or cfg-bar1 or /bar1
      " map-in" $call-parent to bar1
   0 0 my-space io-space-ss or cfg-bar2 or /bar2
      " map-in" $call-parent to bar2
   0 0 my-space io-space-ss or cfg-bar3 or /bar3
      " map-in" $call-parent to bar3
   0 0 my-space io-space-ss or cfg-bar4 or /bar4
      " map-in" $call-parent to bar4
;

: unmap-bars ( -- )
   bar0 if bar0 /bar0 " map-out" $call-parent 0 to bar0 then
   bar1 if bar1 /bar1 " map-out" $call-parent 0 to bar1 then
   bar2 if bar2 /bar2 " map-out" $call-parent 0 to bar2 then
   bar3 if bar3 /bar3 " map-out" $call-parent 0 to bar3 then
   bar4 if bar4 /bar4 " map-out" $call-parent 0 to bar4 then
;

\ ================================================================
\ Controller initialization
\ ================================================================

: init-controller ( -- ok? )
   \ Enable I/O Space + Memory Space + Bus Master in PCI Command Register
   cfg-cmd my-space + " config-w@" $call-parent
   7 or                            \ bits 0=IO, 1=Mem, 2=BusMaster
   cfg-cmd my-space + " config-w!" $call-parent

   \ Enable BA5 indirect access for SATA PHY registers
   enable-ba5-indirect

   \ Software reset both channels via Device Control register
   2 0 do
      i to current-channel
      6 ctl-base ata-devctl + rb!  \ Set SRST + nIEN
      5 ms
      2 ctl-base ata-devctl + rb!  \ Clear SRST, keep nIEN
      d# 50 ms
   loop

   0 to current-channel
   true
;

\ ================================================================
\ Parent open / close
\ ================================================================

\ Packages used when this node itself is opened as a disk (see below).
\ Opening a child node does not pull them in: it passes this node no arguments.
0 instance value boot-deblocker
0 instance value boot-label

headerless

: disk-packages ( -- ok? )
   boot-deblocker 0= if
      present 1 and 0= if false exit then
      " " " deblocker" $open-package to boot-deblocker
      boot-deblocker 0= if false exit then
      my-args " disk-label" $open-package to boot-label
   then
   true
;

external

external

: open ( -- ok? )
   map-bars
   init-controller 0= if unmap-bars false exit then
   0 to present
   2 0 do i probe-channel loop
   \ With arguments this node is being opened as a disk.  disk-label has to
   \ see them now: the boot block has it put a file system on top.
   my-args nip if
      disk-packages dup 0= if unmap-bars then
   else
      true
   then
;

: close ( -- )
   boot-label ?dup if close-package 0 to boot-label then
   boot-deblocker ?dup if close-package 0 to boot-deblocker then
   unmap-bars
;

\ ================================================================
\ The controller node as a disk (port 0)
\
\ Solaris knows the disk as .../sii3512@2:a, with no disk@0,0 below it,
\ and it loads drivers for whatever path it was booted from.  So boot
\ this node itself:  boot /pci@1f,0/pci@1/sii3512@2:a
\
\ Partition offsets are not applied, here or in the disk nodes, so the
\ boot slice must start at cylinder 0.
\ ================================================================

: block-size ( -- n ) sector-size ;
: max-transfer ( -- n ) 8000 ;
: read-blocks ( addr block# #blocks -- #read )
   0 to current-channel read-sectors-pio
;
: write-blocks ( addr block# #blocks -- #written )
   0 to current-channel write-sectors-pio
;

: read ( addr len -- actual )
   disk-packages 0= if 2drop 0 exit then
   " read" boot-deblocker $call-method
;
: write ( addr len -- actual )
   disk-packages 0= if 2drop 0 exit then
   " write" boot-deblocker $call-method
;
: seek ( off.lo off.hi -- status )
   disk-packages 0= if 2drop true exit then
   " seek" boot-deblocker $call-method
;
: load ( addr -- size )
   disk-packages 0= if drop 0 exit then
   boot-label if " load" boot-label $call-method else drop 0 then
;

\ ================================================================
\ Parent external methods (called by children via $call-parent)
\ ================================================================

\ Select channel for subsequent I/O
: set-address ( device# lun -- ok? )
   drop                            \ ignore LUN
   dup 1 > if drop false exit then \ valid range 0-1 (2 SATA ports)
   to current-channel              \ device# maps directly to channel
   0 select-device                 \ SATA: always device 0
   true
;

\ Check device presence from probe bitmask
: device-present? ( device# -- flag )
   present swap 1 swap lshift and 0<>
;

\ Decode/encode unit address for child nodes: "device#,lun"
: decode-unit ( adr len -- lo hi ) decode-2int ;
: encode-unit ( lo hi -- adr len )
   swap <# u#s drop ascii , hold u#s u#>
;

\ DMA memory forwarding for deblocker
: dma-alloc ( n -- v ) " dma-alloc" $call-parent ;
: dma-free ( v n -- ) " dma-free" $call-parent ;

\ PIO block I/O — called by disk children
: pio-read-blocks ( addr block# #blocks -- #read )
   read-sectors-pio
;
: pio-write-blocks ( addr block# #blocks -- #written )
   write-sectors-pio
;

headerless

\ ================================================================
\ Parent properties
\ ================================================================

: make-properties ( -- )
   " sii3512" name
   " ide" device-type
   2 encode-int " #address-cells" property
   0 encode-int " #size-cells" property
;

\ ================================================================
\ CHILD: disk@0,0 — SATA port 0
\ ================================================================

new-device
   " disk" name
   " block" device-type
   " sata-disk" encode-string " compatible" property
   0 encode-int 0 encode-int encode+ " reg" property

   0 instance value deblocker-ih
   0 instance value disklabel-ih

   external

   : block-size ( -- n ) 200 ;       \ 512 bytes
   : max-transfer ( -- n ) 8000 ;    \ 32KB

   : read-blocks ( addr block# #blocks -- #read )
      " pio-read-blocks" $call-parent
   ;
   : write-blocks ( addr block# #blocks -- #written )
      " pio-write-blocks" $call-parent
   ;

   : dma-alloc ( n -- v ) " dma-alloc" $call-parent ;
   : dma-free ( v n -- ) " dma-free" $call-parent ;

   : open ( -- ok? )
      my-unit dup rot                          ( dev# dev# lun )
      " set-address" $call-parent 0= if       ( dev# )
         drop false exit
      then                                     ( dev# )
      " device-present?" $call-parent 0= if
         false exit
      then
      \ Open deblocker for byte-level I/O
      " " " deblocker" $open-package dup 0= if
         false exit
      then
      to deblocker-ih
      \ Open disk-label for partition/boot support (optional)
      my-args " disk-label" $open-package dup if
         to disklabel-ih
      else
         drop
      then
      true
   ;

   : close ( -- )
      disklabel-ih ?dup if close-package 0 to disklabel-ih then
      deblocker-ih ?dup if close-package 0 to deblocker-ih then
   ;

   : read ( addr len -- actual ) " read" deblocker-ih $call-method ;
   : write ( addr len -- actual ) " write" deblocker-ih $call-method ;
   : seek ( off.lo off.hi -- status ) " seek" deblocker-ih $call-method ;
   : load ( addr -- size )
      disklabel-ih if
         " load" disklabel-ih $call-method
      else
         drop 0
      then
   ;

finish-device

\ ================================================================
\ CHILD: disk@1,0 — SATA port 1
\ ================================================================

new-device
   " disk" name
   " block" device-type
   " sata-disk" encode-string " compatible" property
   1 encode-int 0 encode-int encode+ " reg" property

   0 instance value deblocker-ih
   0 instance value disklabel-ih

   external

   : block-size ( -- n ) 200 ;
   : max-transfer ( -- n ) 8000 ;

   : read-blocks ( addr block# #blocks -- #read )
      " pio-read-blocks" $call-parent
   ;
   : write-blocks ( addr block# #blocks -- #written )
      " pio-write-blocks" $call-parent
   ;

   : dma-alloc ( n -- v ) " dma-alloc" $call-parent ;
   : dma-free ( v n -- ) " dma-free" $call-parent ;

   : open ( -- ok? )
      my-unit dup rot
      " set-address" $call-parent 0= if drop false exit then
      " device-present?" $call-parent 0= if false exit then
      " " " deblocker" $open-package dup 0= if false exit then
      to deblocker-ih
      my-args " disk-label" $open-package dup if
         to disklabel-ih
      else drop then
      true
   ;

   : close ( -- )
      disklabel-ih ?dup if close-package 0 to disklabel-ih then
      deblocker-ih ?dup if close-package 0 to deblocker-ih then
   ;

   : read ( addr len -- actual ) " read" deblocker-ih $call-method ;
   : write ( addr len -- actual ) " write" deblocker-ih $call-method ;
   : seek ( off.lo off.hi -- status ) " seek" deblocker-ih $call-method ;
   : load ( addr -- size )
      disklabel-ih if " load" disklabel-ih $call-method else drop 0 then
   ;

finish-device

\ ================================================================
\ Entry point
\ ================================================================

: probe-pci ( -- )
   \ Verify vendor/device ID
   0 my-space + " config-l@" $call-parent
   sii-device-id 10 lshift sii-vendor-id or
   <> if exit then
   make-properties
   finish-device
;

\ Select mode based on loading context:
\ - PCI expansion ROM: probe-pci checks IDs + calls finish-device
\ - TFTP/NVRAMRC:      just install properties (child nodes already created)
true value tftp-test?

tftp-test? if
   make-properties
else
   probe-pci
then

\ ================================================================
\ NVRAMRC Installation
\ ================================================================
\
\ The SiI3512 card has a Mac FCode ROM that creates a WiebeSATA3512@2
\ node during probe-all. Our driver byte-loads into that node to shadow
\ the ROM's definitions with working ones.
\
\ NVRAMRC runs BEFORE probe-all on Ultra 5/10, so we must call
\ probe-all explicitly before cd'ing to the device node. Once
\ NVRAMRC contains probe-all, it owns the boot sequence and must
\ also call install-console and banner.
\
\ Add these lines to NVRAMRC (adjust IPs for your TFTP server):
\
\   probe-all
\   cd /pci@1f,0/pci@1/WiebeSATA3512@2
\   load net:<IP_OF_TFTP>,sii3512.fc,<IP_OF_SUN_HOST>,<IP_OF_GATEWAY>
\   load-base 1 byte-load
\   device-end
\   install-console
\   banner
\
\ IMPORTANT: "load" is a parsing word — do NOT quote the argument.
\   CORRECT:   load net:192.168.0.40,...
\   WRONG:     " net:192.168.0.40,..." load
\
\ One-time setup at ok prompt:
\
\   ok nvalias sata-disk /pci@1f,0/pci@1/sii3512@2/disk@0,0
\   ok setenv boot-device sata-disk
\   ok setenv use-nvramrc? true
\   ok reset-all
\
\ Note: Requires TFTP server to be reachable on every boot.
\ WIP : Standalone operation, requires flash sii3512.fc to the card's EEPROM.
\ ================================================================

end0
