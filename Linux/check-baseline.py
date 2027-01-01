"""Checks that programs run on every x86-64 processor: no function uses instructions newer than the baseline (SSE2),
except those that are only called after asking the processor (CPUID). Run on unstripped programs, as the functions are
known by name; Linux/build-package.sh does.

  python3 check-baseline.py PROGRAM...
"""
import collections
import re
import subprocess
import sys

# AVX and later all begin with v; then BMI, ADX, AES, SHA, SSE3 to SSE4.2 and the like. lzcnt and tzcnt aren't here:
# older processors run them as bsr and bsf, and compilers emit `rep bsf` for that on purpose.
NEWER = re.compile(
    r"^(v[a-z]\w*|andn|bextr|bls(i|r|msk)|bzhi|mulx|pdep|pext|rorx|sarx|shlx|shrx|adcx|adox|aes\w+|pclmul\w*|sha(1|256)\w+"
    r"|movbe|crc32\w*|popcnt\w*|lddqu|movddup|movs[hl]dup|(add|sub)subp[sd]|h(add|sub)p[sd]|ph(add|sub)\w+|pabs[bwd]|palignr"
    r"|pshufb|pmaddubsw|pmulhrsw|psign[bwd]|insertps|extractps|p(insr|extr)[bdq]|blendv?p[sd]|pblend\w+|ptest|round[ps][sd]"
    r"|pmov[sz]x\w+|pm(in|ax)(sb|sd|uw|ud)|pmul(ld|dq)|packusdw|pcmpeqq|pcmpgtq|pcmp[ei]str[im]|dpp[sd]|mpsadbw|phminposuw)$")
# verr, verw: instructions of the 286.
OLD = {"verr", "verw"}

# Functions that ask the processor first, by the library they come from.
DISPATCHED = [
    # swift-crypto's BoringSSL: OPENSSL_ia32cap_P decides which of its assembly is called.
    # Some of its assembly has local names.
    ("BoringSSL", re.compile(
        r"^_*CCryptoBoringSSL|^GFMUL$|^_(aesni|vpaes)_\w+$|^__(bn|ecp_nistz256)_\w*x\w*$|^mulx4x_internal$|^process_extra_in_trailer$"
        r"|^(done|innerloop|karatsuba_loop)_4eced63f144beffcb0247f9c6f67d165$")),
]


def functions(program):
    """The functions with newer instructions: name -> the instructions."""
    found = collections.defaultdict(set)
    name = "?"
    disassembly = subprocess.Popen(["objdump", "-d", "--no-show-raw-insn", "-w", program], stdout=subprocess.PIPE, text=True)
    for line in disassembly.stdout:
        if line.endswith(">:\n"):
            name = line[line.index("<") + 1:-3]
            continue
        parts = line.split("\t")
        if len(parts) < 2:
            continue
        words = parts[1].split()
        if words and words[0] not in OLD and NEWER.match(words[0]):
            found[name].add(words[0])
    if disassembly.wait() != 0:
        sys.exit(f"check-baseline: objdump failed on {program}")
    return found


def main():
    bad = 0
    for program in sys.argv[1:]:
        notes = subprocess.run(["readelf", "-n", "-W", program], stdout=subprocess.PIPE, text=True, check=True).stdout
        needed = re.search(r"x86 ISA needed: (.*)", notes)
        if needed and needed.group(1).strip() not in ("x86-64-baseline", "<None>"):
            print(f"{program}: marked as needing {needed.group(1).strip()}")
            bad += 1
        dispatched = collections.Counter()
        for name, instructions in sorted(functions(program).items()):
            library = next((library for library, pattern in DISPATCHED if pattern.match(name)), None)
            if library:
                dispatched[library] += 1
            else:
                print(f"{program}: {name} uses {', '.join(sorted(instructions))}")
                bad += 1
        print(f"{program}: x86-64 baseline"
              + "".join(f"; {count} functions of {library} beyond it, called after a look at the processor"
                        for library, count in dispatched.items()))
    sys.exit(1 if bad else 0)


main()
