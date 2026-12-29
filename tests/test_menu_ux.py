"""Regression tests for v3.8.0 menu layout, navigation, pause, and EOF handling."""
import pathlib
import re
import subprocess
import tempfile
import unittest

SCRIPT = pathlib.Path(__file__).resolve().parents[1] / "singbox.sh"


def extract_funcs(source, names):
    blocks = []
    for name in names:
        m = re.search(r"^" + re.escape(name) + r"\(\) [\{\(]\n.*?^[\}\)]", source, re.M | re.S)
        if not m:
            line = next((l for l in source.splitlines() if l.startswith(name + "()")), None)
            if not line:
                raise AssertionError(f"function {name} not found")
            blocks.append(line)
        else:
            blocks.append(m.group())
    return "\n\n".join(blocks)


class MenuUXTests(unittest.TestCase):
    def run_ui(self, names, body):
        source = SCRIPT.read_text(encoding="utf-8")
        funcs = extract_funcs(source, names)
        with tempfile.TemporaryDirectory(prefix="sb-ui-") as root:
            prelude = r'''
set -eo pipefail
ROOT="$1"
COLUMNS=44
SCRIPT_VERSION="v3.8.0"
BBR3_REPO="XDflight/bbr3-debs"
WARP_AI_RULE_TAG="geosite-ai"
WARP_MEDIA_RULE_TAG="geosite-stream"
RED=""; GREEN=""; YELLOW=""; BLUE=""; CYAN=""; PLAIN=""; BOLD=""; DIM=""
CONFIG_FILE="$ROOT/config.json"
META_DIR="$ROOT/.meta"
REALITY_META="$META_DIR/reality.txt"
NODE_NAMES_META="$META_DIR/node-names.json"
BIN_FILE="$ROOT/sing-box"
mkdir -p "$META_DIR"
printf '{"inbounds":[{"type":"vless","tag":"vless-reality-443","listen_port":443},{"type":"direct","tag":"forward-80-to-80","listen_port":80,"override_address":"1.1.1.1","override_port":80}],"endpoints":[],"route":{"rules":[]}}\n' > "$CONFIG_FILE"
clear() { :; }
sleep() { :; }
get_singbox_status() { printf '运行中 [v1.14.3]'; }
'''
            res = subprocess.run(
                ["bash", "-c", prelude + "\n" + funcs + "\n" + body, "test", root],
                capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
            return res.stdout

    def test_main_menu_structure_summary_and_eof_exit(self):
        out = self.run_ui(
            [
                "ui_width", "ui_rule", "menu_header", "menu_section", "menu_option",
                "menu_exit", "read_menu_choice", "menu_invalid",
                "inbound_count", "inbound_field", "count_by_type", "ss2022_count",
                "has_warp_endpoint", "nodes_total_count", "home_status_line", "show_menu",
            ],
            r'''
# 主菜单 6/7/8 保持入口；退出与 EOF 不死循环。
menu_bbr() { printf 'opened-bbr\n'; }
menu_firewall() { printf 'opened-firewall\n'; }
menu_tools() { printf 'opened-tools\n'; }
show_menu <<< ''
for key in 6 7 8; do show_menu <<< "$key"; done
(show_menu <<< '0')
show_menu < /dev/null
''',
        )
        self.assertIn("运行中 [v1.14.3] · 节点 1 · 转发 1 · WARP关", out)
        self.assertIn("代理与分流", out)
        self.assertIn("核心与配置", out)
        self.assertIn("网络与系统", out)
        self.assertIn("网络加速", out)
        self.assertIn("防火墙管理", out)
        self.assertIn("8) 检测与运维", out)
        self.assertIn("opened-bbr", out)
        self.assertIn("opened-firewall", out)
        self.assertIn("opened-tools", out)
        self.assertNotIn("无效选项", out)

    def test_bbr_submenu_back_has_no_extra_pause_and_eof_exits(self):
        out = self.run_ui(
            [
                "ui_width", "ui_rule", "menu_header", "menu_section", "menu_option",
                "menu_back", "read_menu_choice", "menu_invalid",
                "menu_bbr", "menu_bbr_advanced", "menu_tcp_buf",
            ],
            r'''
PAUSE_COUNT=0
pause() { PAUSE_COUNT=$((PAUSE_COUNT + 1)); }
sysctl() { echo bbr; }
bbr_kernel_desc() { echo BBRv3; }
bbr_status_short() { exit 1; } # 首页不能调用旧状态探测
bbr_show_status() { echo 'opened-bbr-status'; }
tcp_buf_status() { :; }
tcp_buf_recommend_mb() { echo 8; }
# 进 TCP 缓冲区(3)、高级选项(4)再返回：不多停一次。
menu_bbr <<< $'3\n\n0\n4\n0\n0\n'
[[ "$PAUSE_COUNT" -eq 0 ]]
menu_bbr < /dev/null
printf 'OK pause=%s\n' "$PAUSE_COUNT"
menu_bbr <<< $'4\n1\n0\n0\n'
[[ "$PAUSE_COUNT" -eq 1 ]]
''',
        )
        self.assertIn("OK pause=0", out)
        self.assertIn("opened-bbr-status", out)
        self.assertNotIn("安装 BBRv3 内核", out.split("网络加速 · 高级选项", 1)[0])

    def test_tools_no_duplicate_entries_and_bark_navigation(self):
        out = self.run_ui(
            ["ui_width", "ui_rule", "menu_header", "menu_section", "menu_option",
             "menu_back", "read_menu_choice", "menu_invalid", "menu_tools"],
            r'''
menu_ssh_bark() { echo 'opened-bark'; }
menu_tools <<< $'6\n0\n'
menu_tools < /dev/null
''',
        )
        self.assertIn("网络检测", out)
        self.assertIn("系统维护", out)
        self.assertIn("6) SSH 登录告警（Bark）", out)
        self.assertIn("opened-bark", out)
        self.assertNotIn("防火墙管理", out)
        self.assertNotIn("网络加速", out)

    def test_nodes_and_warp_layouts_and_confirm_cancel(self):
        out = self.run_ui(
            [
                "ui_width", "ui_rule", "menu_header", "menu_section", "menu_option",
                "menu_back", "read_menu_choice", "menu_invalid",
                "inbound_count", "inbound_field", "count_by_type", "ss2022_count",
                "nodes_summary_line", "menu_nodes",
                "has_warp_endpoint", "has_socks5_outbound", "has_ss_outbound", "split_ruleset_outbound",
                "count_split_rules", "warp_summary_short", "manage_socks5_outbound", "manage_ss_outbound",
                "menu_warp_manage", "menu_warp", "manage_named_split_outbound",
            ],
            r'''
PAUSE_COUNT=0
pause() { PAUSE_COUNT=$((PAUSE_COUNT + 1)); }
# 节点管理顶栏含摘要，日常操作在添加节点前；空回车不触发 pause
menu_nodes <<< $'\n0\n'
[[ "$PAUSE_COUNT" -eq 0 ]]
# 出口 IP 自动显示；同次菜单无配置变更不重复检测。
PROBE_COUNT_FILE="$ROOT/probe-count"
view_split_exit_ips() { echo probe >> "$PROBE_COUNT_FILE"; printf 'S5 IPv4：203.0.113.4\n'; }
# 未配置时直接进入添加流程（7=SOCKS5, 8=SS）；空回车刷新不增加 pause。
add_socks5_outbound() { printf 'SOCKS5-menu-dispatched\n'; }
add_ss_outbound() { printf 'SS-menu-dispatched\n'; }
menu_warp <<< $'\n7\n1\ntest\n8\n1\nhome\n0\n'
[[ "$PAUSE_COUNT" -eq 2 ]]
[[ $(wc -l < "$PROBE_COUNT_FILE") -eq 1 ]]
menu_warp < /dev/null
[[ $(wc -l < "$PROBE_COUNT_FILE") -eq 2 ]]
''',
        )
        self.assertIn("共 1 个（VLESS 1 · AnyTLS 0 · SS2022 0 · VMess 0）", out)
        self.assertIn("9) 添加 VMess AEAD + WS 节点（无 TLS 直连）", out)
        self.assertLess(out.index("日常操作"), out.index("添加节点"))
        self.assertLess(out.index("分流规则"), out.index("出口管理"))
        self.assertIn("6) 添加 WARP 出口（免费自动注册）", out)
        self.assertIn("7) SOCKS5 出口 [未配置]", out)
        self.assertIn("8) SS 家宽出口 [未配置]（支持 ss:// 链接）", out)
        self.assertIn("SOCKS5-menu-dispatched", out)
        self.assertIn("SS-menu-dispatched", out)
        self.assertIn("S5 IPv4：203.0.113.4", out)
        self.assertLess(out.index("S5 IPv4：203.0.113.4"), out.index("分流规则"))
        self.assertNotIn("正在检测", out)
        self.assertIn("请选择 [0-9]", out)
        self.assertIn("9) 节点专属规则", out)

    def test_narrow_terminal_no_overwide_fixed_dashes(self):
        source = SCRIPT.read_text(encoding="utf-8")
        code_lines = [l for l in source.splitlines() if not l.lstrip().startswith("#")]
        code = "\n".join(code_lines)
        self.assertNotIn("====================================================", code)
        self.assertNotIn("--------------------------------------------------", code)


if __name__ == "__main__":
    unittest.main()
