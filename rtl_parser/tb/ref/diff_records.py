# Byte-for-byte diff of decoded records, matched by
# (channel, seq_version, seq_num, msg_index).
#
# diff(expected, actual) -> list of error lines (empty = pass).
# expected: [(key, record int)] in wire order. actual: [record int] in
# arrival order (keys come from the records' own context fields).
#
# 1. duplicates in actual   2. missing (expected, not produced)
# 3. extra (produced, not expected)   4. order of the common keys
# 5. mismatches: first one shown field by field, as 81-byte records

import record


def _key(rec):
    v = record.unpack(rec)
    return (v["channel"], v["seq_version"], v["seq_num"], v["msg_index"])


def diff(expected, actual):
    errors = []
    exp = dict(expected)
    act_keys = [_key(r) for r in actual]
    act = dict(zip(act_keys, actual))

    # ---- 1. Duplicates ----
    if len(act) != len(actual):
        seen, dups = set(), []
        for k in act_keys:
            if k in seen:
                dups.append(k)
            seen.add(k)
        errors.append(f"duplicate: {len(dups)} (first {dups[0]})")

    # ---- 2. Missing / 3. Extra ----
    missing = [k for k, _ in expected if k not in act]
    extra = [k for k in act_keys if k not in exp]
    if missing:
        errors.append(f"missing: {len(missing)} (first {missing[0]})")
    if extra:
        errors.append(f"extra: {len(extra)} (first {extra[0]})")

    # ---- 4. Order ----
    exp_common = [k for k, _ in expected if k in act]
    act_common = [k for k in dict.fromkeys(act_keys) if k in exp]
    if exp_common != act_common:
        first = next(i for i, (a, b) in enumerate(zip(exp_common, act_common)) if a != b)
        errors.append(f"order: first difference at position {first}: "
                      f"expected {exp_common[first]}, got {act_common[first]}")

    # ---- 5. Mismatches ----
    bad = [k for k in exp_common if record.to_bytes(exp[k]) != record.to_bytes(act[k])]
    if bad:
        k = bad[0]
        e, a = record.unpack(exp[k]), record.unpack(act[k])
        fields = ", ".join(f"{n}: expected {e[n]:#x} got {a[n]:#x}"
                           for n, _ in record.FIELDS if e[n] != a[n])
        errors.append(f"mismatch: {len(bad)} (first {k}: {fields})")
    return errors
