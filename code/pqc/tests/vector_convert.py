#!/usr/bin/env python3
"""把 NIST ACVP 的测试向量转成 vector_check / provider_check 读的文本格式。

用法：vector_convert.py <ACVP-Server/gen-val/json-files 目录> > vectors.txt
每行一个用例，字段用空格分开，字节串是十六进制：

ML-KEM（internalProjection.json，两边都带完整数据）：
  keygen  <参数集> <tcId> <d> <z> <ek> <dk>
  encaps  <参数集> <tcId> <ek> <m> <c> <k>
  decaps  <参数集> <tcId> <dk> <c> <k>
  ekcheck <参数集> <tcId> <ek> <1 通过 / 0 不通过>
  dkcheck <参数集> <tcId> <dk> <1 通过 / 0 不通过>

ML-DSA（prompt.json 是输入、expectedResults.json 是输出，按 tgId / tcId 合并）：
  mldsa_keygen  <参数集> <tcId> <seed> <pk> <sk>
  mldsa_sign    <参数集> <tcId> <预哈希 0/1> <确定性 0/1> <interface> <externalMu 0/1> <preHash> <hashAlg>
                <context> <sk> <消息或 μ> <rnd 或 -> <签名>
  mldsa_verify  <参数集> <tcId> <interface> <externalMu 0/1> <preHash> <hashAlg> <context>
                <pk> <消息或 μ> <签名> <1 通过 / 0 不通过>
  interface：external（消息）或 internal（直接 μ；externalMu 为 0 时是消息，主机自己算 μ）
  preHash：pure 或 preHash（internal 组没有这个字段，写 -），preHash 时 hashAlg 给出预哈希算法；
  M′ 在测试里拼（mldsa_message_prime），和 provider 一样只是主机侧的事，引擎只看到 μ
  context / hashAlg 为空串时写 -（externalMu 组没有 context 字段）
"""
import json
import os
import sys


def load(base, name):
    with open(os.path.join(base, name, "internalProjection.json"), encoding="utf-8") as f:
        return json.load(f)


def load_merged(base, name):
    """ML-DSA 的 prompt 和 expectedResults 分开存放，按 tgId / tcId 合并成整组数据"""
    with open(os.path.join(base, name, "prompt.json"), encoding="utf-8") as f:
        prompt = json.load(f)
    with open(os.path.join(base, name, "expectedResults.json"), encoding="utf-8") as f:
        expected = json.load(f)
    out = {}
    for g in prompt["testGroups"]:
        out[g["tgId"]] = (g, {t["tcId"]: t for t in g["tests"]})
    for g in expected["testGroups"]:
        attrs, tests = out[g["tgId"]]
        for t in g["tests"]:
            tests[t["tcId"]].update(t)
    return [(attrs, list(tests.values())) for attrs, tests in out.values()]


def field(value):
    return value if value not in (None, "") else "-"


def kem(base, out):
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


def mldsa(base, out):
    for g, tests in load_merged(base, "ML-DSA-keyGen-FIPS204"):
        for t in tests:
            out.append(f"mldsa_keygen {g['parameterSet']} {t['tcId']} {t['seed']} {t['pk']} {t['sk']}")

    for g, tests in load_merged(base, "ML-DSA-sigGen-FIPS204"):
        interface, external_mu = g["signatureInterface"], int(g.get("externalMu", False))
        pre_hash, deterministic = g.get("preHash"), int(g["deterministic"])
        for t in tests:
            msg = t.get("mu") if external_mu else t["message"]
            out.append(" ".join([
                "mldsa_sign", g["parameterSet"], str(t["tcId"]), str(int(pre_hash == "preHash")),
                str(deterministic), interface, str(external_mu), field(pre_hash),
                field(t.get("hashAlg")), field(t.get("context")),
                t["sk"], msg, field(t.get("rnd")), t["signature"],
            ]))

    for g, tests in load_merged(base, "ML-DSA-sigVer-FIPS204"):
        interface, external_mu = g["signatureInterface"], int(g.get("externalMu", False))
        pre_hash = g.get("preHash")
        for t in tests:
            msg = t.get("mu") if external_mu else t["message"]
            out.append(" ".join([
                "mldsa_verify", g["parameterSet"], str(t["tcId"]), interface, str(external_mu),
                field(pre_hash), field(t.get("hashAlg")), field(t.get("context")),
                t["pk"], msg, t["signature"],
                str(int(t["testPassed"])),
            ]))


def main():
    if len(sys.argv) != 2:
        print(__doc__, file=sys.stderr)
        sys.exit(2)
    out = []
    kem(sys.argv[1], out)
    mldsa(sys.argv[1], out)
    print("\n".join(out))


if __name__ == "__main__":
    main()
