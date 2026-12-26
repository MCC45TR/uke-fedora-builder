// SPDX-License-Identifier: MIT
//! Read-only local sampling. No threads, persistent history or command lines.
//! The panel asks for one frame only while the performance tab is visible.
use crate::read;
fn counters(stat: &str, mem: &str, disks: &str, zram: &str) -> [u64; 40] {
    let mut out = [0u64; 40];
    for row in mem.lines() {
        let mut w = row.split_whitespace();
        if let Some(i) = [
            "MemTotal:",
            "MemAvailable:",
            "Cached:",
            "SwapTotal:",
            "SwapFree:",
            "Dirty:",
        ]
        .iter()
        .position(|k| Some(*k) == row.split_whitespace().next())
        {
            out[i] = w.nth(1).and_then(|s| s.parse().ok()).unwrap_or(0);
        }
    }
    for (i, n) in zram.split_whitespace().take(3).enumerate() {
        out[6 + i] = n.parse().unwrap_or(0);
    }
    for row in disks.lines() {
        let cols: Vec<_> = row.split_whitespace().collect();
        if cols.len() < 10
            || !cols[2]
                .strip_prefix("sd")
                .is_some_and(|s| !s.is_empty() && s.bytes().all(|b| b.is_ascii_lowercase()))
        {
            continue;
        }
        for (i, col) in [(9, 5), (10, 9)] {
            out[i] =
                out[i].saturating_add(cols[col].parse::<u64>().unwrap_or(0).saturating_mul(512));
        }
    }
    for line in stat.lines() {
        let mut it = line.split_whitespace();
        let Some(cpu) = it.next().and_then(|s| s.strip_prefix("cpu")) else {
            continue;
        };
        let index = match cpu {
            "" => 0,
            s => match s.parse::<usize>() {
                Ok(n) if n < 12 => n + 1,
                _ => continue,
            },
        };
        let cycles: Vec<u64> = it.take(8).filter_map(|n| n.parse().ok()).collect();
        if cycles.len() < 5 {
            continue;
        }
        let sum = cycles.iter().copied().fold(0u64, u64::saturating_add);
        out[12 + index * 2] = sum;
        out[13 + index * 2] = sum.saturating_sub(cycles[3]).saturating_sub(cycles[4]);
        out[11] = out[11].max(index as u64);
    }
    out
}
#[no_mangle]
extern "C" fn recovery_metrics(out: &mut [u64; 40]) {
    *out = counters(
        &read("/proc/stat"),
        &read("/proc/meminfo"),
        &read("/proc/diskstats"),
        &read("/sys/block/zram0/mm_stat"),
    );
    let mut bytes = 0u64;
    for line in read("/proc/net/dev").lines() {
        if let Some((dev, s)) = line.split_once(':') {
            if dev.trim() == "lo" {
                continue;
            }
            let mut c = s.split_whitespace();
            for col in [c.next(), c.nth(7)].into_iter().flatten() {
                bytes = bytes.saturating_add(col.parse().unwrap_or(0));
            }
        }
    }
    out[38] = bytes;
    out[39] = std::fs::read_dir("/proc")
        .map(|d| {
            d.flatten()
                .filter(|f| f.file_name().to_string_lossy().parse::<u32>().is_ok())
                .count() as u64
        })
        .unwrap_or_default();
}
#[test]
fn memory_and_io_source_units() {
    let a = counters(
        "cpu  10 2 3 80 5 0 0 0 10\ncpu2 1 0 2 1 3",
        "MemTotal: 120 kB\nMemAvailable: 17 kB",
        "8 0 sda 1 0 12 0 3 4 6\n8 1 sda1 1 0 12 0 3 4 6",
        "4096 512 1024",
    );
    assert_eq!(&a[..2], &[120, 17]);
    assert_eq!(&a[6..14], &[4096, 512, 1024, 6144, 3072, 3, 100, 15]);
    assert_eq!(&a[18..20], &[7, 3]);
}
