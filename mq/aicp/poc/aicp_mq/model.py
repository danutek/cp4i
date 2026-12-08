"""Core object model shared by every connector and engine."""
from __future__ import annotations

import fnmatch
from dataclasses import dataclass, field
from typing import Dict, Optional

QUEUE_TYPES = {"QLOCAL", "QALIAS", "QREMOTE", "QMODEL"}
DEFINE_TYPES = QUEUE_TYPES | {"CHANNEL", "PROCESS", "TOPIC", "SUB", "NAMELIST", "LISTENER"}
SECURITY_TYPES = {"AUTHREC", "CHLAUTH"}

TYPE_ALIASES = {
    "QL": "QLOCAL", "QLOCAL": "QLOCAL",
    "QA": "QALIAS", "QALIAS": "QALIAS",
    "QR": "QREMOTE", "QREMOTE": "QREMOTE",
    "QM": "QMODEL", "QMODEL": "QMODEL",
    "CHL": "CHANNEL", "CHANNEL": "CHANNEL",
    "PRO": "PROCESS", "PROCESS": "PROCESS",
    "TOPIC": "TOPIC", "SUB": "SUB", "SUBSCR": "SUB",
    "NL": "NAMELIST", "NAMELIST": "NAMELIST",
    "LSTR": "LISTENER", "LISTENER": "LISTENER",
}


def namespace(objtype: str) -> str:
    """MQ name spaces: all queue types share one, everything else has its own."""
    return "QUEUE" if objtype in QUEUE_TYPES else objtype


def make_key(qmgr: str, objtype: str, name: str) -> str:
    return f"{qmgr}/{objtype}/{name}"


def split_key(key: str):
    qmgr, objtype, name = key.split("/", 2)
    return qmgr, objtype, name


def authrec_name(profile: str, objtype: str, principal: str = "", group: str = "") -> str:
    who = f"principal:{principal}" if principal else f"group:{group}"
    return f"{profile}|{objtype}|{who}"


def chlauth_name(channel: str, rtype: str, match: str) -> str:
    return f"{channel}|{rtype}|{match}"


def mq_generic_match(profile: str, name: str) -> bool:
    """MQ OAM generic profile matching.

    ``?`` = one char, ``*`` = zero or more chars within ONE qualifier,
    ``**`` = zero or more whole qualifiers.  Implemented with a small regex.
    """
    import re

    pq = profile.split(".")
    nq = name.split(".")

    def qual(p: str, n: str) -> bool:
        rx = "".join("[^.]*" if c == "*" else "." if c == "?" else re.escape(c) for c in p)
        return re.fullmatch(rx, n) is not None

    def m(i: int, j: int) -> bool:
        if i == len(pq):
            return j == len(nq)
        if pq[i] == "**":
            return any(m(i + 1, k) for k in range(j, len(nq) + 1))
        if j == len(nq):
            return False
        return qual(pq[i], nq[j]) and m(i + 1, j + 1)

    return m(0, 0)


def glob_match(pattern: str, name: str) -> bool:
    """Simple wildcard used for naming conventions / exporter patterns (fnmatch)."""
    return fnmatch.fnmatchcase(name, pattern)


@dataclass
class MQObject:
    qmgr: str
    objtype: str
    name: str
    attrs: Dict[str, str] = field(default_factory=dict)

    @property
    def key(self) -> str:
        return make_key(self.qmgr, self.objtype, self.name)

    @property
    def subtype(self) -> str:
        if self.objtype == "CHANNEL":
            return self.attrs.get("CHLTYPE", "")
        if self.objtype == "QLOCAL" and self.attrs.get("USAGE") == "XMITQ":
            return "XMITQ"
        if self.objtype == "QREMOTE" and not self.attrs.get("RNAME"):
            return "QMGR_ALIAS"
        return self.objtype

    def get(self, attr: str, default: str = "") -> str:
        return self.attrs.get(attr, default)

    def to_dict(self) -> dict:
        return {"qmgr": self.qmgr, "objtype": self.objtype, "name": self.name,
                "subtype": self.subtype, "attrs": dict(self.attrs)}

    @staticmethod
    def from_dict(d: dict) -> "MQObject":
        return MQObject(d["qmgr"], d["objtype"], d["name"], dict(d.get("attrs", {})))


def is_system_name(name: str, patterns=("SYSTEM.*", "AMQ.*")) -> bool:
    return any(glob_match(p, name) for p in patterns)


def opt(value: Optional[str]) -> str:
    return value or ""
