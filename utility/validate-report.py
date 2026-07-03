#!/usr/bin/env python3
import sys, os, json, csv, re, statistics


def robust_mean(values, iqr_factor=1.5):
    if not values:
        return None
    sorted_vals = sorted(values)
    n = len(sorted_vals)
    q1 = sorted_vals[int(n * 0.25)]
    q3 = sorted_vals[int(n * 0.75)]
    iqr = q3 - q1
    lo = q1 - iqr_factor * iqr
    hi = q3 + iqr_factor * iqr
    filtered = [v for v in sorted_vals if lo <= v <= hi]
    return statistics.mean(filtered) if filtered else statistics.mean(values)


def compute_field_stats(values):
    if not values:
        return None, None, None, None
    return statistics.mean(values), max(values), min(values), statistics.stdev(values) if len(values) > 1 else 0


def fmt_val(v, kind='auto'):
    if v is None:
        return '\u2014'
    if kind == 'coeff':
        return f'{v:.4f}'
    if kind == 'prop':
        return f'{v:.4f}'
    if kind == 'power':
        if abs(v) >= 10000 or (abs(v) < 0.01 and v != 0):
            return f'{v:.4e}'
        return f'{v:.2f}'
    if kind == 'mape':
        return f'{v:.2f}%'
    if abs(v) >= 10000 or (abs(v) < 0.001 and v != 0):
        return f'{v:.4e}'
    if v == int(v):
        return str(int(v))
    return f'{v:.2f}'


def read_json(path):
    try:
        with open(path) as f:
            return json.load(f)
    except (FileNotFoundError, json.JSONDecodeError, OSError):
        return None


def read_timestamps(csv_path):
    result = []
    try:
        with open(csv_path) as f:
            reader = csv.reader(f)
            next(reader, None)
            for row in reader:
                if len(row) >= 4:
                    try:
                        result.append((
                            float(row[0]), float(row[1]),
                            float(row[2]), float(row[3]),
                        ))
                    except ValueError:
                        result.append((None, None, None, None))
    except (FileNotFoundError, OSError):
        pass
    return result


def split_by_window(records, start, ss, sst, end):
    b, d, a = [], [], []
    b_ok = start is not None
    d_ok = ss is not None
    a_ok = sst is not None
    for r in records:
        ts = r.get('timestamp', 0)
        if b_ok and start <= ts < ss:
            b.append(r)
        elif d_ok and ss <= ts < sst:
            d.append(r)
        elif a_ok and sst <= ts and (end is None or ts < end):
            a.append(r)
    return b, d, a


def window_mean(records, field):
    vals = [r.get(field) for r in records if r.get(field) is not None]
    return robust_mean(vals) if vals else None


def get_core_ids(data_dir, exp_num):
    cores_base = os.path.join(data_dir, 'cores')
    if not os.path.isdir(cores_base):
        return []
    ids = []
    for entry in sorted(os.listdir(cores_base)):
        cp = os.path.join(cores_base, entry)
        if os.path.isdir(cp) and entry.isdigit():
            if os.path.isfile(os.path.join(cp, f'{exp_num}.json')):
                ids.append(int(entry))
    return ids


def parse_mape(metrics_file, exp_num):
    if not metrics_file or not os.path.isfile(metrics_file):
        return None
    try:
        with open(metrics_file) as f:
            for line in f:
                m = re.search(rf'Experiment\s+{exp_num}\b.*?mape=([\d.]+)%', line)
                if m:
                    return float(m.group(1))
    except OSError:
        pass
    return None


def find_results_dir(data_dir):
    parts = data_dir.split(os.sep)
    try:
        idx = parts.index('data')
        parts[idx] = 'results'
        return os.sep.join(parts)
    except ValueError:
        return None


def resolve_pairs(path):
    path = os.path.abspath(path)
    pairs = []
    for root, _dirs, files in os.walk(path):
        if 'timestamps.csv' not in files:
            continue
        vdir = root
        parent = os.path.dirname(vdir)
        system = os.path.basename(parent)
        version = os.path.basename(vdir)
        if not system or not version:
            continue
        rdir = find_results_dir(vdir)
        mf = os.path.join(rdir, 'metrics') if rdir else None
        pairs.append((system, version, vdir, mf))
    return pairs


def detect_reference_source(data_dir):
    vd = read_json(os.path.join(data_dir, 'validation', '1.json'))
    if vd:
        host_match = all(
            r.get('consumption') == r.get('consumption_host')
            for r in vd if r.get('consumption') is not None and r.get('consumption_host') is not None
        )
        if host_match and any(r.get('consumption_host') is not None for r in vd):
            return 'host', 'consumption'
        ref_any = any(r.get('consumption') is not None for r in vd)
        if ref_any:
            sd = read_json(os.path.join(data_dir, 'socket', '1.json'))
            if sd and any(r.get('core_domain_consumption') is not None for r in sd):
                return 'socket', 'core_domain_consumption'
            return 'socket', 'consumption'
    if os.path.isfile(os.path.join(data_dir, 'host', '1.json')):
        return 'host', 'consumption'
    sd = read_json(os.path.join(data_dir, 'socket', '1.json'))
    if sd:
        if any(r.get('core_domain_consumption') is not None for r in sd):
            return 'socket', 'core_domain_consumption'
        return 'socket', 'consumption'
    return None, None


def build_table_a(data_dir, metrics_file, exp_num, timestamps):
    start, ss, sst, end = timestamps

    cd = read_json(os.path.join(data_dir, 'consumer', f'{exp_num}.json'))
    sd = read_json(os.path.join(data_dir, 'socket', f'{exp_num}.json'))
    vd = read_json(os.path.join(data_dir, 'validation', f'{exp_num}.json'))
    mape = parse_mape(metrics_file, exp_num)

    if not cd and not sd:
        return None

    cb, cdu, ca = [], [], []
    if cd:
        cb, cdu, ca = split_by_window(cd, start, ss, sst, end)
    sb, sdu, sa = [], [], []
    if sd:
        sb, sdu, sa = split_by_window(sd, start, ss, sst, end)
    vb, vdu, _va = [], [], []
    if vd:
        vb, vdu, _va = split_by_window(vd, start, ss, sst, end)

    c_b = window_mean(cb, 'consumption')
    c_d = window_mean(cdu, 'consumption')
    c_a = window_mean(ca, 'consumption')

    cd_b = window_mean(sb, 'core_domain_consumption')
    cd_d = window_mean(sdu, 'core_domain_consumption')
    cd_a = window_mean(sa, 'core_domain_consumption')

    s_b = window_mean(sb, 'consumption')
    s_d = window_mean(sdu, 'consumption')
    s_a = window_mean(sa, 'consumption')

    r_b = s_b
    r_d = window_mean(vdu, 'consumption') or s_d
    r_a = s_a

    id_consumer = c_b
    id_cd = cd_b
    id_sock = s_b

    mape_str = fmt_val(mape, 'mape') if mape is not None else '\u2014'

    return [
        {'l': 'before',  'c': c_b, 'cd': cd_b, 's': s_b, 'r': r_b, 'm': '\u2014'},
        {'l': 'during',  'c': c_d, 'cd': cd_d, 's': s_d, 'r': r_d, 'm': mape_str},
        {'l': 'after',   'c': c_a, 'cd': cd_a, 's': s_a, 'r': r_a, 'm': '\u2014'},
        {'l': 'bef-idle','c': _sub(c_b, id_consumer), 'cd': _sub(cd_b, id_cd),
         's': _sub(s_b, id_sock), 'r': _sub(r_b, id_sock), 'm': '\u2014'},
        {'l': 'dur-idle','c': _sub(c_d, id_consumer), 'cd': _sub(cd_d, id_cd),
         's': _sub(s_d, id_sock), 'r': r_d, 'm': '\u2014'},
    ]


def _sub(a, b):
    if a is not None and b is not None:
        return a - b
    return None


def build_table_b(data_dir, exp_num, timestamps, phase):
    start, ss, sst, end = timestamps
    if phase == 'before':
        t0, t1 = start, ss
    elif phase == 'during':
        t0, t1 = ss, sst
    elif phase == 'after':
        t0, t1 = sst, end
    else:
        return None

    core_ids = get_core_ids(data_dir, exp_num)
    if not core_ids:
        return None

    cd = read_json(os.path.join(data_dir, 'consumer', f'{exp_num}.json'))
    data = {}

    for cid in core_ids:
        cored = read_json(os.path.join(data_dir, 'cores', str(cid), f'{exp_num}.json'))
        if not cored:
            continue
        wr = [r for r in cored if t0 <= r.get('timestamp', 0) < t1]

        cv = [r.get('coefficient') for r in wr if r.get('coefficient') is not None]
        if cv:
            data.setdefault('core_coef', {})[cid] = robust_mean(cv)

        pv = [r.get('consumption') for r in wr if r.get('consumption') is not None]
        if pv:
            data.setdefault('core_power', {})[cid] = robust_mean(pv)

    if cd:
        wr = [r for r in cd if t0 <= r.get('timestamp', 0) < t1]
        if wr:
            for cid in core_ids:
                pv = []
                for r in wr:
                    props = r.get('core_times_proportion', [])
                    if cid < len(props) and props[cid] is not None:
                        pv.append(props[cid])
                if pv:
                    data.setdefault('process_prop', {})[cid] = robust_mean(pv)

    if not data:
        return None
    return {'phase': phase, 'core_ids': core_ids, 'data': data}


def compute_per_experiment_stats(data_dir, exp_num, timestamps):
    start, ss, sst, end = timestamps

    ref_source, ref_field = detect_reference_source(data_dir)
    if not ref_source:
        return None

    ref_data = read_json(os.path.join(data_dir, ref_source, f'{exp_num}.json'))
    if not ref_data:
        return None

    pre_vals = [r.get(ref_field) for r in ref_data
                if start <= r.get('timestamp', 0) < ss and r.get(ref_field) is not None]
    if not pre_vals:
        return None

    idle_power = statistics.mean(pre_vals)
    pre_mean, pre_max, pre_min, pre_std = compute_field_stats(pre_vals)

    vd = read_json(os.path.join(data_dir, 'validation', f'{exp_num}.json'))
    ref_vals = [r.get('consumption') for r in vd if r.get('consumption') is not None] if vd else []
    if ref_vals:
        ref_mean, ref_max, ref_min, ref_std = compute_field_stats(ref_vals)
    else:
        ref_mean = ref_max = ref_min = ref_std = None

    cd = read_json(os.path.join(data_dir, 'consumer', f'{exp_num}.json'))
    cons_vals = [r.get('consumption') for r in cd
                 if ss <= r.get('timestamp', 0) < sst and r.get('consumption') is not None] if cd else []
    cons_mean = statistics.mean(cons_vals) if cons_vals else None

    return {
        'exp_num': exp_num,
        'idle_power': idle_power,
        'pre_mean': pre_mean, 'pre_max': pre_max, 'pre_min': pre_min, 'pre_std': pre_std,
        'ref_mean': ref_mean, 'ref_max': ref_max, 'ref_min': ref_min, 'ref_std': ref_std,
        'cons_mean': cons_mean,
    }


def render_table_a(rows, md):
    if not rows:
        return '  [no data]'
    headers = ['Row', 'consumer', 'core_domain', 'socket', 'reference', 'mape']
    data = []
    for r in rows:
        data.append([r['l'],
                      fmt_val(r['c'], 'power'),
                      fmt_val(r['cd'], 'power'),
                      fmt_val(r['s'], 'power'),
                      fmt_val(r['r'], 'power'),
                      r['m']])
    if md:
        return _md_table(headers, data, 'Table A: Detailed')
    return _ascii_table(headers, data, 'Table A: Detailed')


def render_table_b(tables, md):
    if not tables:
        return None
    parts = []
    for tb in tables:
        parts.append(_md_core_table(tb) if md else _ascii_core_table(tb))
    return '\n\n'.join(parts)


def _ascii_table(headers, data, title=None):
    cw = [len(h) for h in headers]
    for row in data:
        for i, c in enumerate(row):
            cw[i] = max(cw[i], len(str(c)))
    sep = '+' + '+'.join('-' * (w + 2) for w in cw) + '+'
    out = []
    if title:
        out.append(f'--- {title} ---')
    out.append(sep)
    out.append('| ' + ' | '.join(h.center(cw[i]) for i, h in enumerate(headers)) + ' |')
    out.append(sep)
    for row in data:
        out.append('| ' + ' | '.join(str(c).rjust(cw[i]) for i, c in enumerate(row)) + ' |')
    out.append(sep)
    return '\n'.join(out)


def _md_table(headers, data, title=None):
    out = []
    if title:
        out.append(f'**{title}**')
        out.append('')
    out.append('| ' + ' | '.join(headers) + ' |')
    out.append('| ' + ' | '.join('---' for _ in headers) + ' |')
    for row in data:
        out.append('| ' + ' | '.join(str(c) for c in row) + ' |')
    return '\n'.join(out)


def _ascii_core_table(tb):
    phase = tb['phase']
    cids = tb['core_ids']
    data = tb['data']
    headers = ['type \\\\ core'] + [str(c) for c in cids]
    cw = [len(h) for h in headers]

    def _w(v, k):
        return fmt_val(v, k)

    lab = [('core_coef', 'coeff', 'coeff'),
           ('core_power', 'power', 'power'),
           ('process_prop', 'prop', 'prop')]
    rows = []
    for key, label, kind in lab:
        row = [label]
        for cid in cids:
            v = data.get(key, {}).get(cid)
            s = _w(v, kind)
            row.append(s)
            cw[len(row) - 1] = max(cw[len(row) - 1], len(s))
        rows.append(row)

    sep = '+' + '+'.join('-' * (w + 2) for w in cw) + '+'
    out = [f'--- Core Metrics: {phase} ---', sep]
    out.append('| ' + ' | '.join(h.center(cw[i]) for i, h in enumerate(headers)) + ' |')
    out.append(sep)
    for row in rows:
        out.append('| ' + ' | '.join(str(c).rjust(cw[i]) for i, c in enumerate(row)) + ' |')
    out.append(sep)
    return '\n'.join(out)


def _md_core_table(tb):
    phase = tb['phase']
    cids = tb['core_ids']
    data = tb['data']
    out = [f'**Core Metrics: {phase}**', '']
    headers = ['type \\\\ core'] + [str(c) for c in cids]
    out.append('| ' + ' | '.join(headers) + ' |')
    out.append('| ' + ' | '.join('---' for _ in headers) + ' |')
    for key, label, kind in [('core_coef', 'coeff', 'coeff'),
                               ('core_power', 'power', 'power'),
                               ('process_prop', 'prop', 'prop')]:
        row = [label]
        for cid in cids:
            v = data.get(key, {}).get(cid)
            row.append(fmt_val(v, kind))
        out.append('| ' + ' | '.join(str(c) for c in row) + ' |')
    return '\n'.join(out)


def _stats_row(exp, data, md):
    headers = ['Exp', 'Idle Pwr', 'Ref Mean', 'Ref Max', 'Ref Min', 'Ref Std',
               'Pre Mean', 'Pre Max', 'Pre Min', 'Pre Std']
    row = [
        str(exp),
        fmt_val(data['idle_power'], 'power'),
        fmt_val(data['ref_mean'], 'power'),
        fmt_val(data['ref_max'], 'power'),
        fmt_val(data['ref_min'], 'power'),
        fmt_val(data['ref_std'], 'power'),
        fmt_val(data['pre_mean'], 'power'),
        fmt_val(data['pre_max'], 'power'),
        fmt_val(data['pre_min'], 'power'),
        fmt_val(data['pre_std'], 'power'),
    ]
    return headers, row


def render_per_experiment_stats(stats_list, md, version_label=None):
    if not stats_list:
        return None
    title = f'Per-Experiment Metrics: {version_label}' if version_label else 'Per-Experiment Metrics'
    headers, first_row = _stats_row(stats_list[0]['exp_num'], stats_list[0], md)
    data = [first_row]
    for s in stats_list[1:]:
        _, row = _stats_row(s['exp_num'], s, md)
        data.append(row)
    if md:
        return _md_table(headers, data, title)
    return _ascii_table(headers, data, title)


def render_cross_experiment_summary(stats_list, md, version_label=None):
    if not stats_list:
        return None
    ref_means = [s['ref_mean'] for s in stats_list if s['ref_mean'] is not None]
    cons_means = [s['cons_mean'] for s in stats_list if s['cons_mean'] is not None]
    idle_powers = [s['idle_power'] for s in stats_list if s['idle_power'] is not None]

    headers = ['Metric', 'Mean', 'Max', 'Min', 'Std']
    data = []

    if ref_means:
        rm, rx, rn, rs = compute_field_stats(ref_means)
        data.append(['Mean Reference',
                      fmt_val(rm, 'power'), fmt_val(rx, 'power'),
                      fmt_val(rn, 'power'), fmt_val(rs, 'power')])
    if cons_means:
        cm, cx, cn, cs = compute_field_stats(cons_means)
        data.append(['Mean Consumer',
                      fmt_val(cm, 'power'), fmt_val(cx, 'power'),
                      fmt_val(cn, 'power'), fmt_val(cs, 'power')])
    if idle_powers:
        im, ix, inn, iss = compute_field_stats(idle_powers)
        data.append(['Idle Power',
                      fmt_val(im, 'power'), fmt_val(ix, 'power'),
                      fmt_val(inn, 'power'), fmt_val(iss, 'power')])

    if not data:
        return None

    title = f'Cross-Experiment Summary: {version_label}' if version_label else 'Cross-Experiment Summary'
    if md:
        return _md_table(headers, data, title)
    return _ascii_table(headers, data, title)


def process_version(system, version, data_dir, metrics_file, md):
    tss = read_timestamps(os.path.join(data_dir, 'timestamps.csv'))
    if not tss:
        print('  [no timestamps]')
        return

    mf = metrics_file
    if mf and not os.path.isfile(mf):
        mf = None

    per_exp_stats = []

    for i, ts in enumerate(tss):
        if ts[0] is None:
            continue
        exp_num = i + 1
        print()
        print(f'=== Experiment {exp_num} ===')

        ta = build_table_a(data_dir, mf, exp_num, ts)
        if ta:
            print(render_table_a(ta, md))
        else:
            print('  [no data for Table A]')

        cids = get_core_ids(data_dir, exp_num)
        if cids:
            tbs = []
            for ph in ('before', 'during', 'after'):
                tb = build_table_b(data_dir, exp_num, ts, ph)
                if tb:
                    tbs.append(tb)
            if tbs:
                print()
                r = render_table_b(tbs, md)
                if r:
                    print(r)
        else:
            print()
            print('  [cores data not available for this version]')

        stats = compute_per_experiment_stats(data_dir, exp_num, ts)
        if stats:
            per_exp_stats.append(stats)

    if per_exp_stats:
        print()
        r = render_per_experiment_stats(per_exp_stats, md, version)
        if r:
            print(r)
        print()
        r = render_cross_experiment_summary(per_exp_stats, md, version)
        if r:
            print(r)


def main():
    import argparse
    ap = argparse.ArgumentParser(description='Validation data debugging report')
    ap.add_argument('data_dir', help='Path to validation data directory')
    ap.add_argument('--md', action='store_true', help='Output markdown tables')
    args = ap.parse_args()

    d = args.data_dir
    if not os.path.isdir(d):
        print(f'Error: {d} is not a directory', file=sys.stderr)
        sys.exit(1)

    pairs = resolve_pairs(d)
    if not pairs:
        print(f'No validation data found under {d}', file=sys.stderr)
        sys.exit(1)

    by_sys = {}
    for system, version, vd, mf in pairs:
        by_sys.setdefault(system, []).append((version, vd, mf))

    for system in sorted(by_sys):
        print(f'{"##" if args.md else "=== system:"} {system}')
        for version, vd, mf in sorted(by_sys[system], key=lambda x: x[0]):
            print()
            print(f'{"###" if args.md else "--"} {version}  ({vd})')
            process_version(system, version, vd, mf, args.md)

    print()


if __name__ == '__main__':
    main()
