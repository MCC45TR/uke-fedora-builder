# Recovery memory controls

Open **System and disk → Performance → Memory settings**. The first three
tabs plot RAM, swap, processor utilization and disk and network activity.
The settings tab shows memory pressure over the last ten seconds. The
first percentage measures time when one or more tasks stalled on memory.
The second measures time when all non-idle tasks stalled. A dash indicates
that the kernel does not expose this counter.

Select **Auto**, **512 MiB** or **2 GiB** for the next touchscreen terminal.
Auto uses the available memory at launch, reserving at least 1 GiB and
at least one eighth of available memory. The other choices impose an
additional ceiling. These sizes do not allocate memory in advance.
The temporary workspace uses a separate noswap tmpfs. Its contents
disappear with the worker. The budget does not apply to Fedora or USB.

## Compressed swap

1. Close transfers and sign in locally with a Fedora administrator account.
2. Select 12.5%, 25% or 50% of physical RAM and either LZ4 or Zstd.
   The displayed capacity is limited to 4 GiB. At least 1.5 GiB must be
   available before starting. ZRAM uses memory as it fills.
3. Tap **Start ZRAM** and review the size and compression algorithm.
   A second local touch within 30 seconds activates the virtual device.
4. In **RAM**, compare the original data, compressed data and actual RAM
   consumed by the device. In **Memory settings**, adjust swappiness
   to 40, 100 or 150. Higher values favor moving anonymous pages to swap.
   The value is a kernel setting, not a percentage.
5. **Stop empty ZRAM** restores the previous swappiness and removes the
   device when it has no swapped pages and 1 GiB is available. If it is
   in use, leave it active until the next clean reboot.

The operation creates a new virtual block device through zram-control.
Recovery does not reuse existing devices and refuses a second swap area.
There is no disk-backed swap, persistent swap file or external control
command. These settings last until reboot. Display and input preferences
are saved independently.
