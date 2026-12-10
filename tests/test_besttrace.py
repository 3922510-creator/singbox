"""双栈 BestTrace：模拟跳点/安装器，不运行远程代码或安装软件。"""
import pathlib
import re
import subprocess
import tempfile
import unittest

SCRIPT = pathlib.Path(__file__).resolve().parents[1] / "singbox.sh"


class BestTraceTests(unittest.TestCase):
    def run_shell(self, body):
        source = SCRIPT.read_text()
        functions = "\n".join(
            re.search(r"^" + name + r"\(\) \{\n.*?^\}", source, re.M | re.S).group()
            for name in ("besttrace_analyze_route", "besttrace_hops", "besttrace_print_summary",
                         "besttrace_install", "besttrace_check", "menu_tools")
        )
        with tempfile.TemporaryDirectory(prefix="sb-besttrace-test-") as directory:
            prelude = r'''
set -e -o pipefail
ROOT="$1"
export TMPDIR="$ROOT"
export MARKER="$ROOT/executed"
PAYLOAD='printf "ran\n" > "$MARKER"'
curl() {
    printf '%s\n' "$@" > "$ROOT/curl-args"
    local target
    while (( $# )); do
        if [[ "$1" == -o ]]; then target="$2"; shift; fi
        shift
    done
    printf '%s' "$PAYLOAD" > "$target"
    return "${DOWNLOAD_RC:-0}"
}
pause() { :; }
menu_invalid() { :; }
ip() { printf '%s\n' "$*" >> "$ROOT/routes"; return "${ROUTE_RC:-0}"; }
timeout() {
    printf '%s\n' "$*" >> "$ROOT/deadlines"
    shift 3
    "$@"
}
nexttrace() {
    [[ ! -e /proc/$BASHPID/fd/200 ]] || return 91
    printf '%s\n' "$*" >> "$ROOT/traces"
    printf '%s\n' "${TRACE-1  ${@: -1} AS4837 China}"
    return "${TRACE_RC:-0}"
}
traceroute() {
    printf '%s\n' "$*" >> "$ROOT/native"
    printf '%s\n' "${NATIVE_TRACE-1  ${@: -1} 1 ms}"
    return "${NATIVE_RC:-0}"
}
assert_clean() {
    [[ -z "$(find "$ROOT" -maxdepth 1 -type d -name 'tmp.*' -print)" ]]
}
'''
            result = subprocess.run(
                ["bash", "-c", prelude + functions + "\n" + body, "test", directory],
                text=True, capture_output=True, timeout=10,
            )
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            return result.stdout

    def test_cancel_invalid_and_eof(self):
        self.run_shell(r'''
for input in 0 9 5 $'5\n' $'5\n--help'; do
    besttrace_check <<< "$input"
done
besttrace_check < /dev/null
[[ ! -e "$ROOT/traces" && ! -e "$ROOT/curl-args" ]]
assert_clean
''')

    def test_both_families_summary_and_lock_isolation(self):
        output = self.run_shell(r'''
exec 200>"$ROOT/lock"
besttrace_check <<< ''
[[ $(wc -l < "$ROOT/traces") == 3 ]]
grep -Fxq -- '-4 -q 1 -M -n -C -m 24 219.141.147.210' "$ROOT/traces"
besttrace_check <<< 2
[[ $(wc -l < "$ROOT/traces") == 6 ]]
for target in 240e:4c:4008::1 2408:8899::8 2409:8088::a; do
    grep -Fxq -- "-6 -q 1 -M -n -C -m 24 $target" "$ROOT/traces"
done
[[ -e /proc/$$/fd/200 && ! -e "$ROOT/curl-args" && ! -e "$ROOT/native" ]]
grep -Fq -- '-k 2 15 nexttrace -4' "$ROOT/deadlines"
assert_clean
''')
        self.assertIn("IPv4 回程汇总", output)
        self.assertIn("IPv6 回程汇总", output)
        self.assertIn("电信 240e:4c:4008::1：已到达", output)
        self.assertIn("1  219.141.147.210 AS4837 China", output)
        self.assertIn("1  240e:4c:4008::1 AS4837 China", output)
        self.assertLess(output.index("219.141.147.210 AS4837"), output.index("IPv4 回程汇总"))

    def test_full_presets_and_custom_details(self):
        output = self.run_shell(r'''
besttrace_check <<< 3
[[ $(wc -l < "$ROOT/traces") == 13 ]]
besttrace_check <<< 4
[[ $(wc -l < "$ROOT/traces") == 17 ]]
TRACE=$'1  2001:db8::42 AS4837\n2  *\n3  2001:db8::1 *'
besttrace_check <<< $'5\n2001:db8:0::1'
unset TRACE
besttrace_check <<< $'5\n192.0.2.1'
grep -Fxq -- '-6 -q 1 -M -n -C -m 24 2001:db8::1' "$ROOT/traces"
grep -Fxq -- '-4 -q 1 -M -n -C -m 24 192.0.2.1' "$ROOT/traces"
assert_clean
''')
        self.assertIn("2001:da8::666：已到达", output)
        self.assertIn("1  2001:db8::42 AS4837\n2  *\n3  2001:db8::1 *", output)
        self.assertIn("无回应或无 ASN", output)

    def test_ipv6_without_route_skips_every_probe(self):
        output = self.run_shell(r'''
ROUTE_RC=2
besttrace_check <<< 2
[[ $(wc -l < "$ROOT/routes") == 3 ]]
[[ ! -e "$ROOT/traces" && ! -e "$ROOT/native" ]]
assert_clean
''')
        self.assertIn("跳过（本机无可用 IPv6 路由）", output)

    def test_asn_classification_and_boundaries(self):
        self.run_shell(r'''
for pair in '4809:CN2' '9929:9929' '10099:A 网' '58807:CMIN2' '4837:4837' '58453:CMI' '9808:移动骨干' '4134:163 骨干' '4538:CERNET' '23910:CERNET'; do
    asn=${pair%%:*}; expected=${pair#*:}
    result=$(besttrace_analyze_route "1  2001:db8::1 AS$asn China" 6 0)
    [[ "$result" == *"$expected"* ]]
done
result=$(besttrace_analyze_route '1  2001:db8::1 AS48090 China' 6 0)
[[ "$result" == '未识别（ASN 信息不足）' ]]
result=$(besttrace_analyze_route $'API AS4809\n1  *\n2  *' 6 0)
[[ "$result" == '未识别（ASN 信息不足）' ]]
result=$(besttrace_analyze_route $'\e[32m1  2001:db8::1 AS58807 China\e[0m' 6 0)
[[ "$result" == *CMIN2* ]]
''')

    def test_no_false_gia_gt_or_default_carrier(self):
        self.run_shell(r'''
result=$(besttrace_analyze_route '1  240e::1 AS4809 China' 6 0)
[[ "$result" == '电信 CN2（AS4809；GIA/GT 未判定）' ]]
result=$(besttrace_analyze_route $'1  218.30.48.93 AS4134 US\n2  59.43.181.145 * China Shanghai')
[[ "$result" == '电信 CN2 特征（59.43 跳点；GIA/GT 未判定）' ]]
result=$(besttrace_analyze_route '1  *' 4 0)
[[ "$result" == '未识别（ASN 信息不足）' ]]
''')

    def test_partial_hops_and_timeout_retain_summary(self):
        output = self.run_shell(r'''
TRACE=$'1  2001:db8::42 AS4837\nTrace Stopped: No Destination Response'
besttrace_check <<< 2
TRACE_RC=124
besttrace_check <<< 2
[[ $(wc -l < "$ROOT/traces") == 6 && ! -e "$ROOT/native" ]]
assert_clean
''')
        self.assertIn("目标未响应 · 末跳 2001:db8::42", output)
        self.assertIn("探测超时 · 末跳 2001:db8::42", output)

    def test_no_hops_fallback_and_missing_nexttrace(self):
        output = self.run_shell(r'''
TRACE='NextTrace API unavailable'
TRACE_RC=9
besttrace_check <<< $'5\n192.0.2.1'
[[ $(wc -l < "$ROOT/native") == 1 ]]
[[ $(wc -l < "$ROOT/traces") == 1 ]]
grep -Fq -- '-k 2 10 traceroute -4' "$ROOT/deadlines"
command() {
    if [[ "$*" == '-v nexttrace' ]]; then return 1; fi
    builtin command "$@"
}
NATIVE_TRACE='1  *'
besttrace_check <<< 2
[[ $(wc -l < "$ROOT/native") == 4 && ! -e "$ROOT/curl-args" ]]
assert_clean
''')
        self.assertIn("192.0.2.1：已到达", output)
        self.assertIn("NextTrace API unavailable", output)
        self.assertIn("1  192.0.2.1 1 ms", output)
        self.assertIn("traceroute（不提供 ASN）", output)
        self.assertIn("无响应跳点", output)

    def test_interrupt_stops_remaining_targets(self):
        self.run_shell(r'''
TRACE_RC=130
rc=0
besttrace_check <<< 2 || rc=$?
[[ "$rc" == 130 && $(wc -l < "$ROOT/traces") == 1 ]]
assert_clean
''')

    def test_install_cancel_failure_and_cleanup(self):
        self.run_shell(r'''
command() {
    if [[ "$*" == '-v nexttrace' ]]; then
        [[ -e "$MARKER" ]]
    else
        builtin command "$@"
    fi
}
for answer in n N yes ''; do
    rc=0
    besttrace_install <<< "$answer" || rc=$?
    [[ "$rc" == 2 ]]
done
[[ ! -e "$ROOT/curl-args" ]]
DOWNLOAD_RC=22
rc=0
besttrace_install <<< y || rc=$?
[[ "$rc" == 1 && ! -e "$MARKER" ]]
DOWNLOAD_RC=0
for PAYLOAD in '' '<html>error</html>' 'if then'; do
    rc=0
    besttrace_install <<< y || rc=$?
    [[ "$rc" == 1 && ! -e "$MARKER" ]]
done
PAYLOAD='[[ ! -e /proc/$$/fd/200 ]] || exit 91; printf "ran\n" > "$MARKER"'
exec 200>"$ROOT/lock"
besttrace_install <<< Y
[[ $(cat "$MARKER") == ran && -e /proc/$$/fd/200 ]]
grep -Fxq -- '--proto' "$ROOT/curl-args"
grep -Fxq -- '=https' "$ROOT/curl-args"
assert_clean
''')

    def test_menu_entry_returns_after_failure(self):
        self.run_shell(r'''
menu_header() { :; }
menu_section() { :; }
menu_option() { :; }
menu_back() { :; }
read_menu_choice() { read -r REPLY; }
besttrace_check() { return 17; }
pause() { :; }
menu_tools <<'INPUT'
3
0
INPUT
[[ "$REPLY" == 0 ]]
''')


if __name__ == "__main__":
    unittest.main()
