#!/usr/bin/env python3
"""把 NIST ACVP 的 ML-KEM 测试向量（internalProjection.json）转成 vector_check / provider_check 读的文本格式。

用法：vector_convert.py <ACVP-Server/gen-val/json-files 目录> > ml_kem_vectors.txt
每行一个用例，字段用空格分开，字节串是十六进制：
  keygen  <参数集> <tcId> <d> <z> <ek> <dk>
  encaps  <参数集> <tcId> <ek> <m> <c> <k>
  decaps  <参数集> <tcId> <dk> <c> <k>
  ekcheck <参数集> <tcId> <ek> <1 通过 / 0 不通过>
  dkcheck <参数集> <tcId> <dk> <1 通过 / 0 不通过>
"""
import json
import os
import sys


def load(base, name):
    with open(os.path.join(base, name, "internalProjection.json"), encoding="utf-8") as f:
        return json.load(f)


def main():
    if len(sys.argv) != 2:
        print(__doc__, file=sys.stderr)
        sys.exit(2)
    base = sys.argv[1]
    out = []
    for g in load(base, "ML-KEM-keyGen-FIPS203")["testGroups"]:
        for t in g["tests"]:
            out.append(f"keygen {g['parameterSet']} {t['tcId']} {t['d']} {t['z']} {t['ek']} {t['dk']}")
    for g in load(base, "ML-KEM-encapDecap-FIPS203")["testGroups"]:
        ps, fn = g["parameterSet"], g["function"]
        for t in g["tests"]:
            if fn == "encapsulation":
                out.append(f"encaps {ps} {t['tcId']} {t['ek']} {t['m']} {t['c']} {t['k']}")
            elif fn == "decapsulation":
                out.append(f"decaps {ps} {t['tcId']} {t['dk']} {t['c']} {t['k']}")
            elif fn == "encapsulationKeyCheck":
                out.append(f"ekcheck {ps} {t['tcId']} {t['ek']} {int(t['testPassed'])}")
            elif fn == "decapsulationKeyCheck":
                out.append(f"dkcheck {ps} {t['tcId']} {t['dk']} {int(t['testPassed'])}")
            else:
                sys.exit(f"未知的 function：{fn}")
    print("\n".join(out))


if __name__ == "__main__":
    main()
