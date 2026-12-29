"""Isolated shell regression tests: never source the production entry point."""
import base64
import pathlib
import re
import shutil
import subprocess
import tempfile
import unittest

SCRIPT = pathlib.Path(__file__).resolve().parents[1] / "singbox.sh"


class NodeNamesTests(unittest.TestCase):
    def run_shell(self, body):
        source = SCRIPT.read_text()
        names = ["node_display_name", "read_node_name", "save_node_name",
                 "node_link_fragment", "rename_node", "prompt_delete_index",
                 "inbound_count", "inbound_field", "inbound_node_type", "count_by_type",
                 "ss2022_count", "format_url_host", "apply_config_and_restart",
                 "view_node_links", "add_vmess_ws_node", "vmess_ws_link",
                 "read_vless_ws_path", "read_vless_ws_uuid", "edit_node",
                 "add_reality_node", "add_anytls_node", "menu_nodes", "delete_node"]
        functions = []
        for name in names:
            match = re.search(r"^" + name + r"\(\) \{\n.*?^\}", source, re.M | re.S)
            self.assertIsNotNone(match, name)
            functions.append(match.group())
        pubkey_func = re.search(r"^get_reality_pubkey\(\) \(\n.*?^\)", source, re.M | re.S)
        self.assertIsNotNone(pubkey_func)
        functions.append(pubkey_func.group())
        with tempfile.TemporaryDirectory(prefix="sb-names-test-") as directory:
            prelude = r'''
set -e -o pipefail
META_DIR="$1"
NODE_NAMES_META="$META_DIR/names.json"
CONFIG_FILE="$META_DIR/config.json"
REALITY_META="$META_DIR/reality.txt"
# Explicit isolation: no network, service operations, or real config initialization.
ensure_config() { :; }
get_public_ip() { printf '192.0.2.1'; }
svc_active() { return 0; }
svc_restart() { echo unexpected-restart >&2; return 99; }
sleep() { :; }
command() { if [ "$1" = -v ] && [ "$2" = qrencode ]; then return 1; else builtin command "$@"; fi; }
cat > "$CONFIG_FILE" <<'JSON'
{"inbounds":[{"type":"vless","tag":"vless-reality-443","listen_port":443,"users":[{"uuid":"test-uuid"}],"tls":{"server_name":"example.com","reality":{"short_id":["abc"]}}},{"type":"anytls","tag":"anytls-reality-8444","listen_port":8444,"users":[{"password":"test-password"}],"tls":{"server_name":"example.com","reality":{"short_id":["def"]}}}],"route":{"rules":[{"inbound":["vless-reality-443"],"outbound":"direct"}]}}
JSON
'''
            result = subprocess.run(["bash", "-c", prelude + "\n" + "\n".join(functions) + "\n" + body,
                                     "test", directory], capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_vmess_ws_create_cancel_and_export(self):
        self.run_shell(r'''
original=$(<"$CONFIG_FILE")
: > "$META_DIR/core"; chmod +x "$META_DIR/core"; BIN_FILE="$META_DIR/core"
get_public_ip() { printf '2001:db8::1'; }
read_valid_port() { local p; read -r p; printf '%s' "${p:-$2}"; }
apply_config_and_restart() { printf '%s' "$1" > "$CONFIG_FILE"; }
report_firewall_port() { printf '%s\n' "$*" > "$META_DIR/firewall"; }
UUID=12345678-1234-1234-1234-123456789abc
add_vmess_ws_node <<< $'\n\n测试\n'"$UUID"$'\nn'
[[ $(<"$CONFIG_FILE") == "$original" && ! -e "$META_DIR/firewall" ]]
output=$(add_vmess_ws_node <<< $'\n\n测试\n'"$UUID"$'\ny')
jq -e --arg uuid "$UUID" '.inbounds[-1] | .listen_port==15949 and .type=="vmess" and .users==[{name:"default",uuid:$uuid,alterId:0}] and .transport=={type:"ws",path:"/api/v1/stream"} and (has("tls") | not)' "$CONFIG_FILE"
[[ $(<"$META_DIR/firewall") == '15949 tcp' ]]
link=$(grep -o 'vmess://[^[:space:]]*' <<< "$output")
printf '%s' "${link#vmess://}" | base64 -d | jq -e --arg uuid "$UUID" '.id==$uuid and .ps=="测试" and .add=="2001:db8::1" and .aid=="0" and .net=="ws" and .path=="/api/v1/stream" and .tls==""'
view_node_links > "$META_DIR/links"
grep -Fq "$link" "$META_DIR/links"
[[ $(prompt_delete_index '删除节点' node <<<'3') == 2 ]]
add_vmess_ws_node <<< $'16000\n/other-path\n第二个\n'"$UUID"$'\ny'
jq -e '.inbounds[-1] | .listen_port==16000 and .transport.path=="/other-path"' "$CONFIG_FILE"
''')

    def test_edit_all_node_types_preserves_tags_routes_and_other_users(self):
        self.run_shell(r'''
read_valid_port() { local p; read -r p; printf '%s' "${p:-$2}"; }
port_in_use() { [[ "$1" == 443 ]]; }
apply_config_and_restart() { printf '%s' "$1" > "$CONFIG_FILE"; }
report_firewall_port() { printf '%s\n' "$*" >> "$META_DIR/firewall"; }
key=$(printf '%043d=' 0)
new_uuid=12345678-1234-1234-1234-123456789abc
jq '.inbounds[0].tls.reality += {enabled:true,handshake:{server:"example.com",server_port:443},private_key:"keep"}
    | .inbounds[1].users += [{password:"other"}]
    | .inbounds += [{type:"vmess",tag:"vmess-ws-direct-15949",listen_port:15949,users:[{uuid:"old",alterId:0}],transport:{type:"ws",path:"/old"}},
      {type:"shadowsocks",tag:"ss2022-8388",listen_port:8388,method:"2022-blake3-aes-256-gcm",password:"old"}]' "$CONFIG_FILE" > "$META_DIR/setup"
cp "$META_DIR/setup" "$CONFIG_FILE"
edit_node <<< $'1\n\n'"$new_uuid"$'\nnew.example.com\nABCDEF\ny'
edit_node <<< $'2\n\n1\nnew-anytls\ny'
edit_node <<< $'3\n443\n15950\n\n/api/v1/stream\ny'
edit_node <<< $'4\n8389\ninvalid:\n'"$key"$'\ny'
jq -e --arg uuid "$new_uuid" --arg key "$key" '
  (.route.rules[0].inbound == ["vless-reality-443"]) and
  (.inbounds[0] | .users[0].uuid == $uuid and (.tls | .server_name=="new.example.com" and
    .reality.handshake.server=="new.example.com" and .reality.short_id==["abcdef"] and .reality.private_key=="keep")) and
  (.inbounds[1].users == [{password:"new-anytls"},{password:"other"}]) and
  (.inbounds[2] | .tag=="vmess-ws-direct-15949" and .listen_port==15950 and .users[0]=={uuid:"old",alterId:0} and .transport.path=="/api/v1/stream") and
  (.inbounds[3] | .tag=="ss2022-8388" and .listen_port==8389 and .password==$key and .method=="2022-blake3-aes-256-gcm")' "$CONFIG_FILE"
[[ $(<"$META_DIR/firewall") == $'15950 tcp\n8389 tcp,udp' ]]
''')

    def test_roundtrip_encoding_clear_and_corruption(self):
        self.run_shell(r'''
tag=vless-reality-443
[ "$(node_display_name "$tag")" = "$tag" ]
name='香港 01 #A & B / "专线" \\n'
save_node_name "$tag" "$name"
[ "$(node_display_name "$tag")" = "$name" ]
[ "$(stat -c %a "$NODE_NAMES_META")" = 600 ]
[ "$(node_link_fragment "$tag")" = "$(printf %s "$name" | jq -sRr @uri)" ]
save_node_name anytls-reality-8444 '日本'
save_node_name "$tag" ''
[ "$(node_display_name "$tag")" = "$tag" ]
[ "$(node_display_name anytls-reality-8444)" = 日本 ]
printf broken > "$NODE_NAMES_META"
if save_node_name "$tag" changed; then exit 1; fi
[ "$(cat "$NODE_NAMES_META")" = broken ]
[ "$(find "$META_DIR" -name '*.tmp.*' | wc -l)" = 0 ]
''')

    def test_rename_actual_selection_without_config_change(self):
        self.run_shell(r'''
before=$(sha256sum "$CONFIG_FILE")
rename_node <<< $'2\n日本 东京 #2\n'
[ "$(node_display_name anytls-reality-8444)" = '日本 东京 #2' ]
[ "$(sha256sum "$CONFIG_FILE")" = "$before" ]
rename_node <<< $'2\n\n'
[ "$(node_display_name anytls-reality-8444)" = anytls-reality-8444 ]
rename_node <<< '0'
[ "$(sha256sum "$CONFIG_FILE")" = "$before" ]
''')

    def test_list_and_share_links_for_both_protocols(self):
        self.run_shell(r'''
printf '%s|%043d\n' vless-reality-443 0 anytls-reality-8444 0 > "$REALITY_META"
save_node_name vless-reality-443 '香港 #1'
save_node_name anytls-reality-8444 '日本 & 2'
output=$(view_node_links)
[[ "$output" = *'VLESS-Reality | 香港 #1'* ]]
[[ "$output" = *'AnyTLS-Reality | 日本 & 2'* ]]
[[ "$output" = *"#$(node_link_fragment vless-reality-443)"* ]]
[[ "$output" = *"#$(node_link_fragment anytls-reality-8444)"* ]]
''')

    @unittest.skipUnless(shutil.which("openssl"), "OpenSSL is required for key recovery")
    def test_share_links_recover_from_missing_empty_and_invalid_public_keys(self):
        # RFC 7748 section 6.1: Alice's published X25519 test key pair.
        def key(hexadecimal):
            return base64.urlsafe_b64encode(bytes.fromhex(hexadecimal)).decode().rstrip("=")

        private = key("77076d0a7318a57d3c16c17251b26645df4c2f87ebc0992ab177fba51db92c2a")
        public = key("8520f0098930a754748b7ddcb43ef75a0dbf3a0d26381af4eba4a98eaa9b4e6a")
        self.run_shell(f"private='{private}'\npublic='{public}'\n" + r'''
jq --arg key "$private" '.inbounds[].tls.reality |= (. + {enabled:true,private_key:$key})' \
  "$CONFIG_FILE" > "$CONFIG_FILE.new"
mv "$CONFIG_FILE.new" "$CONFIG_FILE"
check_links() {
    output=$(view_node_links)
    grep -Eq "anytls://.*&pbk=$public&" <<< "$output"
    grep -Eq "vless://.*&pbk=$public&" <<< "$output"
    [[ "$output" != *"$private"* ]]
}
before=$(sha256sum "$CONFIG_FILE")
check_links
[ ! -e "$REALITY_META" ]
printf '%s\n' 'anytls-reality-8444|' 'vless-reality-443|invalid' > "$REALITY_META"
check_links
[ "$(sha256sum "$CONFIG_FILE")" = "$before" ]
''')

    def test_share_links_skip_nodes_without_public_or_private_key(self):
        self.run_shell(r'''
output=$(view_node_links 2> "$META_DIR/warnings")
[[ "$output" != *://* ]]
[ "$(grep -c '无法取得 REALITY 公钥' "$META_DIR/warnings")" = 2 ]
''')

    def test_validation_and_eof(self):
        self.run_shell(r'''
long=$(printf '%081d' 0)
name=$(read_node_name <<< "$long
合法中文")
[ "$name" = 合法中文 ]
name=$(read_node_name <<< $'bad\tname\n正常\n')
[ "$name" = 正常 ]
if read_node_name < /dev/null; then exit 1; fi
''')

    def test_create_both_protocols_and_qr_payload(self):
        self.run_shell(r'''
BIN_FILE="$META_DIR/mock-core"
cat > "$BIN_FILE" <<'MOCK'
#!/bin/bash
case "$2" in
reality-keypair) printf 'PrivateKey: private\nPublicKey: public\n' ;;
uuid) printf uuid ;;
rand) printf abc123 ;;
esac
MOCK
chmod +x "$BIN_FILE"
read_valid_port() { printf '%s' "$2"; }
singbox_version_ge() { return 0; }
save_and_check_config() { printf '%s' "$1" > "$CONFIG_FILE"; }
save_reality_meta() { :; }
report_firewall_port() { :; }
svc_restart() { :; }
command() { if [ "$1" = -v ] && [ "$2" = qrencode ]; then return 0; else builtin command "$@"; fi; }
qrencode() { printf '%s' "$3" > "$META_DIR/qr-link"; }
add_reality_node <<< $'example.com\n香港 #1\ny\n'
[ "$(node_display_name vless-reality-443)" = '香港 #1' ]
[[ "$(cat "$META_DIR/qr-link")" = vless://*"#$(node_link_fragment vless-reality-443)" ]]
add_anytls_node <<< $'example.com\n日本 & 2\ny\n'
[ "$(node_display_name anytls-reality-8444)" = '日本 & 2' ]
[[ "$(cat "$META_DIR/qr-link")" = anytls://*"#$(node_link_fragment anytls-reality-8444)" ]]
jq -e '.inbounds | length == 4' "$CONFIG_FILE"
''')


if __name__ == "__main__":
    unittest.main()
