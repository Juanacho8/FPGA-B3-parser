# intent.jsonl -> expected decoded records (docs/DESIGN.md section 2).
#
# 1. row_record(row): one intent row -> record values for record.pack().
#    Every payload field not in row["fields"] is absent (value 0): this
#    covers both template-missing and version-absent fields.
# 2. expected(folder, feed): (key, record) in that feed's wire order (its
#    pcap's packet order, then msg_index), key = (channel, sequenceVersion,
#    sequenceNumber, msg_index). Only templates 50/51/52, only packets
#    present in that feed's pcap, and in faulty packets (manifest "faults")
#    only messages before the fault.

import json
import struct

import pcap
import record

DECODED = {50, 51, 52}

# intent.jsonl field name -> record field name
NAMES = {
    "securityID": "security_id",
    "matchEventIndicator": "match_event_ind",
    "mDUpdateAction": "md_update_action",
    "mDEntryType": "md_entry_type",
    "mDEntryPx": "md_entry_px",
    "mDEntrySize": "md_entry_size",
    "enteringFirm": "entering_firm",
    "mDInsertTimestamp": "md_insert_ts",
    "secondaryOrderID": "secondary_order_id",
    "rptSeq": "rpt_seq",
    "transactTime": "transact_time",
    "mDEntryPrevSize": "md_entry_prev_size",
}


# ---- 1. One row ----
def row_record(row):
    values = {
        "channel": row["channel"],
        "seq_version": row["sequenceVersion"],
        "seq_num": row["sequenceNumber"],
        "msg_index": row["index"],
        "template_id": row["templateId"],
        "schema_version": row["version"],
    }
    absent = (1 << len(record.PAYLOAD)) - 1
    for name, value in row["fields"].items():
        field = NAMES[name]
        if isinstance(value, str):                 # char: ASCII byte, "" = 0
            value = ord(value) if value else 0
        values[field] = value
        absent &= ~(1 << record.ABSENT_BIT[field])
    values["absent"] = absent
    return values


def key(values):
    return (values["channel"], values["seq_version"], values["seq_num"], values["msg_index"])


# ---- 2. A whole data set ----
def expected(folder, feed="A"):
    # 2a. Packets actually in the pcap, with their position in it
    position = {}
    for payload in pcap.payloads(folder / f"feed{feed}.pcap"):
        if len(payload) >= 16:
            channel, _, version, seq = struct.unpack_from("<BBHI", payload, 0)
            position.setdefault((channel, version, seq), len(position))

    # 2b. Faulty packets: messages from the fault on are not expected
    manifest = json.loads((folder / "manifest.json").read_text())
    cut = {}
    for fault in manifest.get("faults") or []:
        if fault["fault"] != "short":
            pkt = (fault["channel"], fault["sequenceVersion"], fault["sequenceNumber"])
            cut[pkt] = fault["messages_before"]

    # 2c. Rows, then sorted into wire order
    out = []
    for line in (folder / "intent.jsonl").read_text().splitlines():
        row = json.loads(line)
        pkt = (row["channel"], row["sequenceVersion"], row["sequenceNumber"])
        if row["templateId"] not in DECODED or pkt not in position:
            continue
        if pkt in cut and row["index"] >= cut[pkt]:
            continue
        values = row_record(row)
        out.append((key(values), record.pack(values)))
    out.sort(key=lambda kv: (position[kv[0][:3]], kv[0][3]))
    return out
