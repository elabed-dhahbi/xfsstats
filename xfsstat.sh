#!/usr/bin/env python3
"""
xfsstats -- XFS statistics monitor, watch(1)-style in-place refresh
Reads /proc/fs/xfs/stat, computes per-interval deltas, redraws the full
screen each tick. Modelled on the SGI 'kramer' tool output format.

Usage:  xfsstats [interval [count]]
        xfsstats 2        # refresh every 2 s (default), run forever
        xfsstats 1 30     # 1 s interval, 30 samples then exit
        xfsstats 5 1      # single snapshot (absolute counts)
"""

import sys, time, signal, shutil, os

# /proc/fs/xfs/stat field mapping — each line-key → positional field names
FIELDS = {
    'extent_alloc': ['extent_alloc','allocb','freex','freeb'],
    'abt':          ['abt_lookup','abt_compare','abt_insrec','abt_delrec'],
    'blk_map':      ['blk_mapr','blk_mapw','blk_unmap','add_exlist',
                     'del_exlist','look_exlist','cmp_exlist'],
    'bmbt':         ['bmbt_lookup','bmbt_compare','bmbt_insrec','bmbt_delrec'],
    'dir':          ['dir_lookup','dir_create','dir_remove','dir_getdent'],
    'trans':        ['trans_sync','trans_async','trans_empty'],
    'ig':           ['ig_attempts','ig_found','ig_frecycle','ig_missed',
                     'ig_dup','ig_reclaims','ig_attrchg'],
    'log':          ['log_writes','log_blocks','noiclogs','log_force','force_sleep'],
    'push_ail':     ['push_ail_try','push_ail_pushbuf','push_ail_restarts',
                     'flush','pinned','locked','flushing','sleep','push','success'],
    'xstrat':       ['xstrat_quick','xstrat_split'],
    'rw':           ['write_calls','read_calls'],
    'attr':         ['attr_get','attr_set','attr_remove','attr_list'],
    'icluster':     ['iflush_count','iclr_flushcnt','iclr_flushinode'],
    'vnodes':       ['vnodes_active','vnodes_rele','alloc','get',
                     'hold','reclaim','remove','free'],
}

# Counters with special diagnostic meaning
DIAG = {
    'noiclogs':          ('CRITICAL', 'journal buffer starvation — add logbufs=8 to mount options'),
    'ig_missed':         ('WARN',     'inode cache misses — lookups hitting disk'),
    'ig_reclaims':       ('WARN',     'inodes evicted from cache — slab under memory pressure'),
    'force_sleep':       ('WARN',     'log force sleeps — sync flushes stalling callers'),
    'push_ail_restarts': ('INFO',     'AIL restarts — metadata writeback contention'),
    'trans_sync':        ('INFO',     'sync transactions — check for wsync mount option'),
}

# Display layout: sections with their counters
SECTIONS = [
    ('Extents & Allocation',  ['extent_alloc','allocb','freex','freeb']),
    ('Alloc B-tree (abt)',    ['abt_lookup','abt_compare','abt_insrec','abt_delrec']),
    ('Block Map',             ['blk_mapr','blk_mapw','blk_unmap','add_exlist','del_exlist']),
    ('B-tree Map (bmbt)',     ['bmbt_lookup','bmbt_compare','bmbt_insrec','bmbt_delrec']),
    ('Directory ops',         ['dir_lookup','dir_create','dir_remove','dir_getdent']),
    ('Transactions',          ['trans_sync','trans_async','trans_empty']),
    ('Inode cache (ig)',      ['ig_attempts','ig_found','ig_missed','ig_frecycle',
                               'ig_dup','ig_reclaims','ig_attrchg']),
    ('Log / Journal',         ['log_writes','log_blocks','noiclogs','log_force','force_sleep']),
    ('AIL push',              ['push_ail_try','push_ail_pushbuf','push_ail_restarts',
                               'pinned','locked','flushing']),
    ('Read / Write',          ['write_calls','read_calls']),
    ('Inode flush',           ['iflush_count','iclr_flushcnt','iclr_flushinode']),
    ('Vnodes',                ['vnodes_active','alloc','get','hold','reclaim','remove','free']),
    ('Attrs',                 ['attr_get','attr_set','attr_remove','attr_list']),
]

# ANSI
R='\033[0m'; B='\033[1m'; D='\033[2m'
RED='\033[91m'; YEL='\033[93m'; GRN='\033[92m'; CYN='\033[96m'; MAG='\033[95m'
BG_HDR='\033[48;5;234m'   # dark bg for header bar
BG_SEC='\033[48;5;233m'   # slightly lighter for section headers

HIDE_CURSOR='\033[?25l'; SHOW_CURSOR='\033[?25h'
CLEAR_SCREEN='\033[2J\033[H'

def cols():
    return shutil.get_terminal_size((120,40)).columns

def read_stat():
    vals = {}
    try:
        with open('/proc/fs/xfs/stat') as f:
            for line in f:
                parts = line.split()
                key = parts[0]
                if key in FIELDS:
                    for name, val in zip(FIELDS[key], parts[1:]):
                        vals[name] = int(val)
    except FileNotFoundError:
        return None
    return vals

def delta(new, old):
    if old is None:
        return {k: v for k, v in new.items()}
    return {k: new[k] - old.get(k, 0) for k in new}

def fv(name, v, w=12):
    """Format a counter value with colour coding."""
    s = f'{v:>{w},}'
    if name == 'noiclogs' and v > 0:
        return f'{RED}{B}{s}{R}'
    if name in ('ig_missed', 'ig_reclaims', 'force_sleep') and v > 0:
        return f'{YEL}{s}{R}'
    if v == 0:
        return f'{D}{s}{R}'
    return s

def render(d, prev, interval, sample, elapsed):
    w = cols()
    lines = []

    # ── Header bar ──────────────────────────────────────────────────────────
    ts  = time.strftime('%Y-%m-%d %H:%M:%S')
    tag = f' xfsstats  /proc/fs/xfs/stat  every {interval}s  sample #{sample}  {ts} '
    lines.append(f'{BG_HDR}{B}{CYN}{tag:<{w}}{R}')

    # ── Inode hit rate (prominent) ────────────────────────────────────────
    att = d.get('ig_attempts', 0)
    fnd = d.get('ig_found', 0)
    if att > 0:
        rate = fnd / att * 100
        c = GRN if rate > 50 else YEL if rate > 20 else RED
        hr_str = f'  inode hit rate: {c}{B}{rate:5.1f}%{R}  {D}({fnd:,} found / {att:,} attempts){R}'
    else:
        hr_str = f'  inode hit rate: {D}  n/a{R}'
    lines.append(hr_str)

    # ── Diagnostics bar ───────────────────────────────────────────────────
    issues = [(k, lv, msg) for k, (lv, msg) in DIAG.items() if d.get(k, 0) > 0]
    if issues:
        lines.append('')
        for k, lv, msg in issues:
            v   = d[k]
            c   = RED if lv == 'CRITICAL' else YEL if lv == 'WARN' else CYN
            ico = '✖' if lv == 'CRITICAL' else '⚠' if lv == 'WARN' else '·'
            lines.append(f'  {c}{B}{ico} {k}={v:,}{R}  {D}{msg}{R}')
    else:
        lines.append(f'  {D}no anomalies detected{R}')

    lines.append('')

    # ── Counter sections ──────────────────────────────────────────────────
    COL_W   = 14   # value column width (with comma formatting)
    NAME_W  = 18   # counter name width
    PER_ROW = 4    # counters per row

    for title, keys in SECTIONS:
        # section header
        sec_hdr = f' {title} '
        lines.append(f'{BG_SEC}{B}{sec_hdr:<{w}}{R}')

        pairs = [(k, d.get(k, 0)) for k in keys]
        for i in range(0, len(pairs), PER_ROW):
            row = pairs[i:i+PER_ROW]
            parts = '  '.join(
                f'{D}{n:<{NAME_W}}{R}{fv(n, v, COL_W)}'
                for n, v in row
            )
            lines.append('  ' + parts)
        lines.append('')

    # ── Footer ────────────────────────────────────────────────────────────
    footer = f' interval={interval}s  Ctrl-C to quit '
    lines.append(f'{D}{footer}{R}')

    return '\n'.join(lines)

def run(interval, count):
    # clean exit on Ctrl-C
    def _exit(*_):
        sys.stdout.write(SHOW_CURSOR + '\n')
        sys.exit(0)
    signal.signal(signal.SIGINT, _exit)

    sys.stdout.write(HIDE_CURSOR)
    prev   = None
    sample = 1

    while count is None or sample <= count:
        cur = read_stat()
        if cur is None:
            sys.stdout.write(SHOW_CURSOR)
            print(f'{RED}Error: /proc/fs/xfs/stat not found — is an XFS filesystem mounted?{R}',
                  file=sys.stderr)
            sys.exit(1)

        d = delta(cur, prev)

        # in-place redraw
        screen = CLEAR_SCREEN + render(d, prev, interval, sample,
                                       (sample - 1) * interval)
        sys.stdout.write(screen)
        sys.stdout.flush()

        prev    = cur
        sample += 1
        if count is None or sample <= count:
            time.sleep(interval)

    sys.stdout.write(SHOW_CURSOR + '\n')

if __name__ == '__main__':
    a = sys.argv[1:]
    iv  = float(a[0]) if len(a) > 0 else 2.0
    cnt = int(a[1])   if len(a) > 1 else None
    run(iv, cnt)
