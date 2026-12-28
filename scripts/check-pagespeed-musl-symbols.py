#!/usr/bin/env python3
"""Native musl ELF gate. Do not accept arbitrary host-process symbols."""
import pathlib
import re
import subprocess
import sys

ALLOWED = {
    "libc.musl-x86_64.so.1", "libc.musl-aarch64.so.1",
    "libstdc++.so.6", "libgcc_s.so.1", "libz.so.1",
    "libbrotlidec.so.1", "libbrotlicommon.so.1", "libzstd.so.1",
    "libidn2.so.0", "libnghttp2.so.14",
}
CRYPTO = """SSL_ SSLv23_ SSLeay TLS_ TLSv1_ DTLS_ DTLSv1_
EVP_ CRYPTO_ OPENSSL_ OpenSSL_ BORINGSSL_ OSSL_ ossl_ FIPS_ ERR_ ENGINE_
SHA1 SHA224 SHA256 SHA384 SHA512 MD4 MD5 RIPEMD160 BLAKE2B256 SIPHASH_
HMAC HKDF CMAC_ AES_ DES_ RC4 BF_ CAST_ CTR_DRBG_ RAND_
BN_ EC_ ECDSA_ ECDH_ ED25519_ X25519 RSA_ RSAPublicKey_ RSAPrivateKey_
DSA_ DSAparams_ DH_ DHparams_ HRSS_ SPAKE2_ XWING_
MLDSA44_ MLDSA65_ MLDSA87_ MLKEM768_ MLKEM1024_ SLHDSA_ TRUST_TOKEN_
ASN1_ BIO_ BUF_ CBS_ CBB_ OBJ_ PEM_ CONF_ NCONF_ CMS_
PKCS5_ PKCS7_ PKCS8_ PKCS12_ NETSCAPE_SPK
X509_ X509V3_ GENERAL_NAME GENERAL_SUBTREE_ NAME_CONSTRAINTS_
POLICY_CONSTRAINTS_ POLICY_MAPPING_ POLICYINFO_ POLICYQUALINFO_
CERTIFICATEPOLICIES_ USERNOTICE_ NOTICEREF_ DISPLAYTEXT_ DIRECTORYSTRING_
OTHERNAME_ EDIPARTYNAME_ ACCESS_DESCRIPTION_ AUTHORITY_INFO_ACCESS_
AUTHORITY_KEYID_ BASIC_CONSTRAINTS_ EXTENDED_KEY_USAGE_ CRL_DIST_POINTS_
DIST_POINT_ ISSUING_DIST_POINT_
d2i_ i2d_ i2a_ a2i_ i2s_ s2i_ i2c_ c2i_ i2o_ o2i_ i2t_ sk_ lh_""".split()
EXPORTS = {"ngx_modules", "ngx_module_names", "ngx_module_order"}


def readelf(*args):
    return subprocess.check_output(["readelf", "-W", *args], text=True)


def symbols(path):
    for line in readelf("--dyn-syms", str(path)).splitlines():
        fields = line.split()
        if len(fields) >= 8 and re.fullmatch(r"\d+:", fields[0]):
            if fields[4] in ("GLOBAL", "WEAK", "UNIQUE"):
                yield fields[4], fields[5], fields[6], fields[7]


def exports(path):
    result = set()
    for bind, vis, index, name in symbols(path):
        if index != "UND" and vis in ("DEFAULT", "PROTECTED"):
            if "@@" in name:
                result.add(name.split("@@")[0])
            result.add(name.replace("@@", "@"))
    return result


def check(path):
    errors = []
    dynamic = readelf("-d", path)
    needed = re.findall(r"\(NEEDED\).*?\[([^\]]+)\]", dynamic)
    if not any(n.startswith("libc.musl-") for n in needed):
        errors.append("missing direct musl libc dependency")
    if re.search(r"\((RPATH|RUNPATH)\)", dynamic):
        errors.append("unexpected RPATH/RUNPATH")
    providers = set()
    for lib in needed:
        if lib not in ALLOWED:
            errors.append("unexpected NEEDED: " + lib)
            continue
        candidates = [pathlib.Path(d, lib) for d in ("/lib", "/usr/lib")]
        found = next((p for p in candidates if p.is_file()), None)
        if found is None:
            errors.append("missing native runtime library: " + lib)
            continue
        providers.update(exports(found))
    nginx = {sym for sym in exports("/usr/sbin/nginx") if sym.startswith("ngx_")}
    actual = exports(path)
    if actual != EXPORTS:
        errors.append(f"unexpected exports: {sorted(actual - EXPORTS)}; missing: {sorted(EXPORTS - actual)}")
    for bind, vis, index, name in symbols(path):
        if index != "UND":
            continue
        base = name.split("@")[0]
        if base.startswith(tuple(CRYPTO)) or "@GLIBC_" in name:
            errors.append("forbidden crypto/glibc reference: " + name)
            continue
        # Exact version for versioned references, default version (or
        # unversioned native musl export) otherwise. Nginx API only.
        if name in providers or name in nginx:
            continue
        if bind == "WEAK" and (base in ("__gmon_start__", "__register_frame_info", "__deregister_frame_info")
                               or base.startswith(("_ITM_", "_ZGTt", "__gcov_", "_ZTH"))):
            continue
        errors.append("unresolved native reference: " + name)
    if errors:
        raise SystemExit("\n".join(errors))
    print("PASS: musl ELF symbols accounted for; only nginx exports; no host crypto")


if __name__ == "__main__":
    if len(sys.argv) != 2:
        raise SystemExit("usage: check-pagespeed-musl-symbols.py module.so")
    check(sys.argv[1])
