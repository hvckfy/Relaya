#!/bin/bash -p
# Run from this checkout or another directory. Point RELAYA_FIXTURE_SWIFT_CORE at
# an existing no-VNC SwiftCoreTests directory with the current route FFI. Never fetch packages or launch Relaya.
set -euo pipefail
umask 077

if [[ $# != 0 && ( $# != 1 || $1 != --terminal-only ) ]]; then
    echo "Usage: RELAYA_FIXTURE_SWIFT_CORE=/path/to/SwiftCoreTests bash $0 [--terminal-only]" >&2
    exit 2
fi

if [[ $(/usr/bin/uname -s) != Darwin || $EUID == 0 ]]; then
    echo "NOT RUN: requires macOS and a non-root account" >&2
    exit 77
fi

script_dir=$(cd -P -- "$(/usr/bin/dirname -- "$0")" && pwd)
root=$(cd -P -- "${RELAYA_REPO_ROOT:-$script_dir/..}" && pwd)
swift_core=${RELAYA_FIXTURE_SWIFT_CORE:-$script_dir/SwiftCoreTests}
if [[ -d "$swift_core" ]]; then swift_core=$(cd -P -- "$swift_core" && pwd); fi
developer=$(/usr/bin/env -i HOME=/var/empty /usr/bin/xcode-select -p 2>/dev/null || :)
python="$developer/usr/bin/python3"
swift="$developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/swiftc"
go=$(command -v go || :)
gofmt=$(command -v gofmt || :)
if [[ ! -x "$swift" ]]; then swift="$developer/usr/bin/swiftc"; fi
for tool in "$python" "$go" "$gofmt" /usr/bin/sandbox-exec /usr/bin/ssh /usr/bin/ssh-keygen; do
    if [[ ! -x "$tool" ]]; then
        echo "NOT RUN: selected developer tools, Go, sandbox-exec, or system OpenSSH unavailable" >&2
        exit 77
    fi
done
gopath=${GOPATH:-$HOME/go}
cache=${GOMODCACHE:-${gopath%%:*}/pkg/mod}

tmp=$(/usr/bin/mktemp -d /private/tmp/relaya-proxy.XXXXXXXX)
trap '/usr/bin/find "$tmp" -type d -exec /bin/chmod u+w {} +; /bin/rm -rf -- "$tmp"' EXIT
/bin/mkdir "$tmp/home"
cd -- "$tmp"
/bin/cat > fixture.py <<'PY'
import json
import os
from pathlib import Path
import platform
import pwd
import select
import shutil
import subprocess
import sys

tmp = Path.cwd()
home = tmp / "home"
ssh = "/usr/bin/ssh"
sandbox = "/usr/bin/sandbox-exec"
alias = "fixture-target"
proof = "relaya-synthetic-target"
remote_stderr = "relaya-synthetic-remote-stderr"
debug_sentinel = "relaya-fixture-expanded-proxy"
read_command = "cat /relaya-fixture-proof"
relay_command = "relaya-fixture-relay"
user = "fixture-user"
skip = 77

go_source = r'''
package main

import (
	"bytes"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"os"
	"time"

	"golang.org/x/crypto/ssh"
)

func signer(path string) (ssh.Signer, error) {
	rawKey, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	return ssh.ParsePrivateKey(rawKey)
}

func publicKey(path string) (ssh.PublicKey, error) {
	rawKey, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	key, _, _, _, err := ssh.ParseAuthorizedKey(rawKey)
	return key, err
}

func config(role string) (*ssh.ServerConfig, error) {
	hostKey, err := signer(role + "-host")
	if err != nil {
		return nil, err
	}
	clientKey, err := publicKey(role + "-client.pub")
	if err != nil {
		return nil, err
	}
	cfg := &ssh.ServerConfig{
		MaxAuthTries: 2,
		PublicKeyCallback: func(conn ssh.ConnMetadata, key ssh.PublicKey) (*ssh.Permissions, error) {
			if conn.User() != "fixture-user" || !bytes.Equal(key.Marshal(), clientKey.Marshal()) {
				return nil, errors.New("wrong fixture identity")
			}
			return nil, nil
		},
	}
	cfg.AddHostKey(hostKey)
	return cfg, nil
}

func bridge(channel ssh.Channel, target string) error {
	conn, err := net.DialTimeout("tcp4", target, 5*time.Second)
	if err != nil {
		return err
	}
	defer conn.Close()
	if err := conn.SetDeadline(time.Now().Add(10 * time.Second)); err != nil {
		return err
	}
	done := make(chan struct{})
	go func() {
		defer close(done)
		_, _ = io.Copy(conn, channel)
		_ = conn.(*net.TCPConn).CloseWrite()
	}()
	_, err = io.Copy(channel, conn)
	_ = channel.Close()
	_ = conn.Close()
	<-done
	return err
}

func handle(conn net.Conn, cfg *ssh.ServerConfig, command, target string) {
	defer conn.Close()
	if err := conn.SetDeadline(time.Now().Add(12 * time.Second)); err != nil {
		return
	}
	session, channels, globals, err := ssh.NewServerConn(conn, cfg)
	if err != nil {
		return
	}
	defer session.Close()
	go ssh.DiscardRequests(globals)
	for incoming := range channels {
		if incoming.ChannelType() != "session" {
			_ = incoming.Reject(ssh.Prohibited, "only the fixed fixture session is allowed")
			return
		}
		channel, requests, err := incoming.Accept()
		if err != nil {
			return
		}
		defer channel.Close()
		for req := range requests {
			var exec struct{ Command string }
			if req.Type != "exec" || ssh.Unmarshal(req.Payload, &exec) != nil || exec.Command != command {
				_ = req.Reply(false, nil)
				return
			}
			if err := req.Reply(true, nil); err != nil {
				return
			}
			go func() {
				if other, ok := <-requests; ok {
					_ = other.Reply(false, nil)
					_ = channel.Close()
				}
			}()
			if target != "" {
				if err := bridge(channel, target); err != nil {
					log.Print("fixture bridge failed")
				}
				return
			}
			if _, err := io.WriteString(channel, "relaya-synthetic-target\n"); err != nil {
				return
			}
			if _, err := io.WriteString(channel.Stderr(), "relaya-synthetic-remote-stderr\n"); err != nil {
				return
			}
			_, _ = channel.SendRequest("exit-status", false, ssh.Marshal(struct{ Status uint32 }{0}))
			return
		}
		return
	}
}

func serve(listener net.Listener, cfg *ssh.ServerConfig, events *os.File, role, command, target string) {
	for {
		conn, err := listener.Accept()
		if err != nil {
			log.Fatal("fixture accept failed")
		}
		if _, err := events.WriteString(role + "\n"); err != nil {
			log.Fatal("fixture audit write failed")
		}
		go handle(conn, cfg, command, target)
	}
}

func probeAgentRejection(port string) error {
	key, err := signer("jump-client")
	if err != nil {
		return err
	}
	host, err := publicKey("jump-host.pub")
	if err != nil {
		return err
	}
	conn, err := ssh.Dial("tcp4", net.JoinHostPort("127.0.0.1", port), &ssh.ClientConfig{
		User: "fixture-user", HostKeyCallback: ssh.FixedHostKey(host),
		Auth: []ssh.AuthMethod{ssh.PublicKeys(key)}, Timeout: 5 * time.Second,
	})
	if err != nil {
		return err
	}
	defer conn.Close()
	channel, _, err := conn.OpenChannel("session", nil)
	if err != nil {
		return err
	}
	defer channel.Close()
	ok, err := channel.SendRequest("auth-agent-req@openssh.com", true, nil)
	if err != nil {
		return err
	}
	if ok {
		return errors.New("fixture jump accepted agent forwarding")
	}
	return nil
}

func main() {
	if len(os.Args) == 2 {
		if err := probeAgentRejection(os.Args[1]); err != nil {
			log.Fatal("fixture agent rejection probe failed: ", err)
		}
		return
	}
	jumpConfig, err := config("jump")
	if err != nil {
		log.Fatal("fixture jump key setup failed")
	}
	targetConfig, err := config("target")
	if err != nil {
		log.Fatal("fixture target key setup failed")
	}
	jump, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		log.Fatal("fixture jump listener failed")
	}
	target, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		log.Fatal("fixture target listener failed")
	}
	events, err := os.OpenFile("accepts", os.O_CREATE|os.O_APPEND|os.O_WRONLY, 0600)
	if err != nil {
		log.Fatal("fixture audit setup failed")
	}
	fmt.Println(jump.Addr().(*net.TCPAddr).Port, target.Addr().(*net.TCPAddr).Port)
	go serve(jump, jumpConfig, events, "jump", "relaya-fixture-relay", target.Addr().String())
	serve(target, targetConfig, events, "target", "cat /relaya-fixture-proof", "")
}
'''

swift_source = r'''
import Foundation
@testable import RelayaCore

@main struct ProxyFixture {
    static func main() async throws {
        let args = CommandLine.arguments
        let config = URL(fileURLWithPath: args[2])
        if args[1] == "--write-route" {
            let store = SSHConfigStore(url: config)
            let snapshot = try store.loadDocument()
            let host = try SSHHostEditorSnapshot(document: snapshot, alias: "fixture-target").host
            let preview = try snapshot.updated(host: host, originalAlias: host.alias, route: .command(args[3]))
            try store.save(preview, replacing: snapshot)
        } else {
            try await serve(config: config, directory: config.deletingLastPathComponent())
        }
    }

    nonisolated static func serve(config: URL, directory: URL) async throws {
        let marker = directory.appending(path: "mcp.executor")
        let hosts = try SSHConfigParser.load(from: config)
        var fixturePolicy = MCPPolicy(enabled: true, defaultMode: .readOnly)
        fixturePolicy.deny = ["fixture-target": ["echo explicit-denial"]]
        let policy = fixturePolicy
        let execute = MCPServer.standardExecutor(askpassExecutable: "/usr/bin/false", configURL: config)
        let server = MCPServer(
            hosts: { hosts }, policy: { policy }, log: MCPLog(url: directory.appending(path: "mcp-log.jsonl")),
            execute: { host, command, timeout in
                do {
                    try Data("executor\n".utf8).write(to: marker)
                    return await execute(host, command, timeout)
                } catch {
                    return ProcessResult(status: -1, stdout: "", stderr: "fixture executor failed")
                }
            },
            confirm: { _, _, _ in false }, loginGatePath: directory.appending(path: "login-gate.json").path)
        await server.run()
    }
}
'''


def run(args, **kwargs):
    return subprocess.run([str(x) for x in args], capture_output=True, text=True, timeout=15, **kwargs)


def make_profile(name, real_homes, *, loopback=False):
    profile = tmp / name
    paths = {"/Users", "/private/var/root", "/private/etc/ssh", "/Library/Keychains",
             "/private/var/Keychains", str(tmp / "blocked-probe"), *real_homes}
    for path in paths:
        if not path.startswith("/") or tmp == Path(path) or Path(path) in tmp.parents:
            raise RuntimeError("cannot separate fixture from account or configuration directory")
    blocked = " ".join(f"(subpath {json.dumps(path, ensure_ascii=False)})" for path in sorted(paths))
    rules = [
        "(version 1)", "(allow default)",
        "(deny network*)",
        f"(deny file-read* file-write* {blocked})",
        f'(deny file-write* (require-all (require-not (subpath "{tmp}"))'
        ' (require-not (literal "/dev/null"))))',
        '(deny mach-lookup (global-name-regex #".*(securityd|keychain|secd).*"))',
    ]
    if loopback:
        rules += ['(allow network-outbound (remote tcp "localhost:*"))',
                  '(allow network-bind (local tcp "localhost:*"))',
                  '(allow network-inbound (local tcp "localhost:*"))']
    profile.write_text("\n".join(rules) + "\n")
    return profile


def build_helper(root, swift_core, developer, swift, profile):
    package = root / "apps/swift"
    ffi = swift_core / "Frameworks/RelayaCoreFFI.xcframework/macos-arm64_x86_64"
    rust = swift_core / "Sources/RelayaRust/relaya_core.swift"
    sdk = developer / "Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk"
    if not sdk.is_dir():
        sdk = developer / "SDKs/MacOSX.sdk"
    if not (swift.is_file() and sdk.is_dir() and ffi.is_dir() and rust.is_file()):
        print("NOT RUN: MCP helper needs a local Swift toolchain, SDK, and no-VNC RELAYA_FIXTURE_SWIFT_CORE path",
              flush=True)
        return False
    sources = [
        "MCP/MCPPolicy.swift", "MCP/MCPServer.swift", "AskpassBroker.swift", "KeyInstaller.swift",
        "KeychainStore.swift", "Localization.swift", "LoginGateFile.swift", "ProcessRunner.swift",
        "RelayaPaths.swift", "ServerOS.swift", "SSHConfigDocument.swift", "SSHConfigParser.swift",
        "SSHConfigStore.swift", "SSHErrorText.swift", "SSHHost.swift", "SSHHostEditorSnapshot.swift",
        "SSHKeys.swift", "StreamTransfer.swift",
    ]
    shutil.copytree(ffi, tmp / "ffi")
    (tmp / "core").mkdir()
    for source in sources:
        shutil.copyfile(package / "Sources/RelayaCore" / source, tmp / "core" / Path(source).name)
    shutil.copyfile(rust, tmp / "relaya_core.swift")
    (tmp / "ProxyFixture.swift").write_text(swift_source)
    common = [sandbox, "-f", profile, swift, "-sdk", sdk, "-target", f"{platform.machine()}-apple-macosx15.0",
              "-module-cache-path", tmp / "module-cache", "-I", tmp / "ffi/Headers", "-I", tmp]
    commands = [
        [*common, "-swift-version", "5", "-parse-as-library", "-emit-module", "-emit-object",
         "-module-name", "RelayaRust", "-emit-module-path", "RelayaRust.swiftmodule",
         "relaya_core.swift", "-o", "RelayaRust.o"],
        [*common, "-swift-version", "6", "-parse-as-library", "-enable-testing", "-emit-module", "-emit-object",
         "-whole-module-optimization", "-module-name", "RelayaCore", "-emit-module-path", "RelayaCore.swiftmodule",
         *sorted((tmp / "core").glob("*.swift")), "-o", "RelayaCore.o"],
        [*common, "-swift-version", "6", "-parse-as-library", "ProxyFixture.swift", "RelayaCore.o",
         "RelayaRust.o", tmp / "ffi/librelaya_core.a", "-o", "proxy-mcp"],
    ]
    for command in commands:
        result = subprocess.run([str(x) for x in command], capture_output=True, text=True, timeout=120)
        if result.returncode:
            print("NOT RUN: MCP helper could not build against the local Swift/core artifacts", flush=True)
            for line in result.stderr.splitlines():
                if "error:" in line or "sandbox_apply:" in line:
                    print(line, file=sys.stderr)
            return False
    return True


def require(condition, label):
    if not condition:
        raise RuntimeError(label)


def build_responder(go, gofmt, cache, profile):
    crypto = cache / "golang.org/x/crypto@v0.59.0"
    if not (crypto / "ssh").is_dir():
        print("NOT RUN: cached golang.org/x/crypto@v0.59.0 is required", flush=True)
        return False
    shutil.copytree(crypto, tmp / "crypto")
    modules = """module relaya-proxy-fixture

go 1.26.0

require golang.org/x/crypto v0.59.0
replace golang.org/x/crypto => ./crypto
"""
    sys_module = cache / "golang.org/x/sys@v0.50.0"
    if sys_module.is_dir():
        shutil.copytree(sys_module, tmp / "sys")
        modules += "replace golang.org/x/sys => ./sys\n"
    (tmp / "go.mod").write_text(modules)
    (tmp / "main.go").write_text(go_source)
    (tmp / "go-tmp").mkdir()
    env = dict(os.environ, GOENV="off", GOWORK="off", GOTELEMETRY="off", GOPROXY="off",
               GOSUMDB="off", GOTOOLCHAIN="local", CGO_ENABLED="0", GOCACHE=str(tmp / "go-cache"),
               GOPATH=str(tmp / "gopath"), GOMODCACHE=str(tmp / "go-mod-cache"), TMPDIR=str(tmp / "go-tmp"))
    formatted = run([sandbox, "-f", profile, gofmt, "-w", "main.go"], env=env)
    require(formatted.returncode == 0, "offline Go fixture gofmt failed")
    built = subprocess.run([sandbox, "-f", profile, go, "build", "-mod=mod", "-trimpath",
                            "-o", "proxy-responder", "."], env=env, timeout=180)
    return built.returncode == 0


def generate_keys():
    for name in ("jump-host", "jump-client", "target-host", "target-client", "untrusted-host"):
        require(run(["/usr/bin/ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-C", name, "-f", name]).returncode == 0,
                "ephemeral key generation failed")


def configure(jump, target, mcp_ready):
    for replaced in ("none", "target", "jump"):
        lines = []
        for role, port in [("jump", jump), ("target", target)]:
            name = "untrusted-host" if replaced == role else f"{role}-host"
            key = " ".join((tmp / f"{name}.pub").read_text().split()[:2])
            lines.append(f"[127.0.0.1]:{port} {key}\n")
        (tmp / f"known-{replaced}").write_text("".join(lines))
    relay = tmp / "relay"
    relay.write_text(f"""#!/bin/sh
[ "$#" -eq 3 ] && [ "$1" = 127.0.0.1 ] && [ "$2" = {target} ] && [ "$3" = {debug_sentinel} ] || exit 1
printf 'relay\\n' >> '{tmp}/relay.calls'
exec {ssh} -F '{tmp}/nested-config' -T fixture-jump {relay_command}
""")
    relay.chmod(0o700)
    common = f"""\
Host *
    User {user}
    BatchMode yes
    ConnectTimeout 5
    IdentitiesOnly yes
    IdentityAgent none
    AddKeysToAgent no
    IgnoreUnknown UseKeychain
    UseKeychain no
    ForwardAgent no
    StrictHostKeyChecking yes
    UpdateHostKeys no
    GlobalKnownHostsFile /dev/null
    KnownHostsCommand none
    HostKeyAlgorithms ssh-ed25519
    UserKnownHostsFile {tmp}/known-none
"""
    (tmp / "nested-config").write_text(f"""\
Host fixture-jump
    HostName 127.0.0.1
    Port {jump}
    IdentityFile {tmp}/jump-client
{common}""")
    outer = tmp / "outer-config"
    route = f"{relay} %h %p {debug_sentinel}"
    route_directive = "" if mcp_ready else f"    ProxyCommand {route}\n"
    outer.write_text(f"""\
Host {alias}
    HostName 127.0.0.1
    Port {target}
    IdentityFile {tmp}/target-client
    LogLevel DEBUG3
    LogVerbose *
{route_directive}{common}""")
    if mcp_ready:
        edited = run([tmp / "proxy-mcp", "--write-route", outer, route])
        require(edited.returncode == 0 and f"ProxyCommand {route}" in outer.read_text()
                and "ProxyCommand" not in outer.with_suffix(".bak").read_text(),
                "Relaya config editor did not save the fixture route")
        print("PASS: Relaya config editor preview and store wrote the isolated route", flush=True)


def counts():
    relay = tmp / "relay.calls"
    accepts = (tmp / "accepts").read_text().splitlines()
    return (relay.read_text().count("\n") if relay.exists() else 0, accepts.count("jump"), accepts.count("target"))


def check_effective_config(jump, target):
    for role, port, config, name in [("jump", jump, "nested-config", "fixture-jump"),
                                      ("target", target, "outer-config", alias)]:
        result = run([ssh, "-G", "-F", tmp / config, "-T", name])
        options = dict(line.split(" ", 1) for line in result.stdout.splitlines())
        expected = {
            "hostname": "127.0.0.1",
            "port": str(port),
            "identityfile": str(tmp / f"{role}-client"),
            "identityagent": "none",
            "forwardagent": "no",
            "userknownhostsfile": str(tmp / "known-none"),
            "globalknownhostsfile": "/dev/null",
        }
        if role == "target":
            expected["proxycommand"] = f"{tmp}/relay %h %p {debug_sentinel}"
        require(result.returncode == 0 and port > 1024
                and all(options.get(key) == value for key, value in expected.items())
                and options.get("stricthostkeychecking") in ("true", "yes"),
                f"unexpected effective SSH options for {role} alias")
    print("PASS: system ssh resolves both aliases to isolated loopback options without forwarding an agent", flush=True)


def terminal_checks(jump):
    def connect(*options, command=read_command, config="outer-config", host=alias, tty="-T"):
        return run([ssh, "-F", tmp / config, tty, *options, host, command])

    result = connect()
    require(result.returncode == 0 and result.stdout == proof + "\n"
            and counts() == (1, 1, 1),
            f"terminal alias did not traverse both synthetic responders: exit={result.returncode}, counts={counts()}")
    bad_target = connect("-o", f"UserKnownHostsFile={tmp}/known-target")
    require(bad_target.returncode == 255 and "Host key verification failed" in bad_target.stderr
            and counts() == (2, 2, 2),
            "terminal accepted a mismatched target host key")
    nested = tmp / "nested-config"
    original = nested.read_text()
    nested.write_text(original.replace("known-none", "known-jump"))
    try:
        bad_jump = connect()
        require(bad_jump.returncode == 255 and "Host key verification failed" in bad_jump.stderr
                and counts() == (3, 3, 2),
                "a mismatched jump host key did not stop the route at the jump")
    finally:
        nested.write_text(original)
    print("PASS: system ssh via alias and nested -T relay, with strict host-key rejection on both hops", flush=True)

    outer = (tmp / "outer-config").read_text()
    (tmp / "wrong-target-config").write_text(outer.replace("/target-client", "/jump-client"))
    denied = connect(config="wrong-target-config")
    require(denied.returncode == 255 and "Permission denied (publickey)" in denied.stderr
            and counts() == (4, 4, 3), "target did not reject the jump client key")
    nested.write_text(original.replace("/jump-client", "/target-client"))
    try:
        denied = connect()
        require(denied.returncode == 255 and "Permission denied (publickey)" in denied.stderr
                and counts() == (5, 5, 3), "jump did not reject the target client key")
    finally:
        nested.write_text(original)
    print("PASS: each responder rejects the other hop's client key", flush=True)

    denied = connect(command="echo wrong-command")
    require(denied.returncode != 0 and proof not in denied.stdout and "exec request failed" in denied.stderr,
            "target accepted a command other than the fixed fixture read")
    denied = connect(config="nested-config", host="fixture-jump", tty="-tt", command=relay_command)
    require(denied.returncode != 0 and "PTY allocation request failed" in denied.stderr
            and counts() == (6, 7, 4), "jump accepted PTY or opened target for a PTY request")
    agent_probe = run([tmp / "proxy-responder", jump])
    require(agent_probe.returncode == 0 and counts() == (6, 8, 4),
            "jump accepted agent forwarding or opened target for an agent request")
    print("PASS: target rejects other commands; jump rejects PTY and agent forwarding without opening the target",
          flush=True)


def mcp_request(command):
    messages = [
        {"jsonrpc": "2.0", "id": 1, "method": "initialize",
         "params": {"protocolVersion": "2025-06-18", "clientInfo": {"name": "synthetic fixture"}}},
        {"jsonrpc": "2.0", "method": "notifications/initialized"},
        {"jsonrpc": "2.0", "id": 2, "method": "tools/call",
         "params": {"name": "run_command", "arguments": {
             "host": alias, "command": command, "timeout_seconds": 8}}},
    ]
    (tmp / "mcp.executor").unlink(missing_ok=True)
    result = run([tmp / "proxy-mcp", "--serve", tmp / "outer-config"],
                 input="".join(json.dumps(m) + "\n" for m in messages))
    require(result.returncode == 0, "MCP fixture process failed")
    init, response = [json.loads(line) for line in result.stdout.splitlines()]
    require(init["id"] == 1 and init["result"]["serverInfo"]["name"] == "relaya" and response["id"] == 2,
            "MCP fixture stdio handshake failed")
    log = (tmp / "mcp-log.jsonl").read_text()
    require(debug_sentinel not in result.stdout and debug_sentinel not in result.stderr and debug_sentinel not in log,
            "expanded ProxyCommand sentinel reached MCP response, stderr, or log")
    return response["result"]


def mcp_denials():
    before = counts()
    for command, reason in [(f"echo no > {tmp}/denied-write", "только для чтения"),
                            ("echo explicit-denial", "запрещена правилом")]:
        denied = mcp_request(command)
        require(denied["isError"] is True and reason in denied["content"][0]["text"],
                "MCP did not return the expected policy denial")
        require(not (tmp / "mcp.executor").exists() and not (tmp / "denied-write").exists()
                and counts() == before,
                "MCP denial invoked the executor or relay")
    print("PASS: MCP read-only and explicit denials did not invoke the production executor or relay", flush=True)


def mcp_allowed(target):
    baseline = run([ssh, "-F", tmp / "outer-config", "-o", "LogLevel=ERROR", alias, read_command])
    require(baseline.returncode == 0
            and f"Executing proxy command: exec {tmp}/relay 127.0.0.1 {target} {debug_sentinel}" in baseline.stderr,
            "fixture LogVerbose did not force the expanded sentinel at LogLevel=ERROR")
    print("PASS: control with LogLevel=ERROR alone exposes the synthetic expanded ProxyCommand", flush=True)
    before = counts()
    allowed = mcp_request(read_command)
    text = allowed["content"][0]["text"]
    logged = json.loads((tmp / "mcp-log.jsonl").read_text().splitlines()[-1])
    require(allowed["isError"] is False and proof in text and "[exit code: 0]" in text
            and "[stderr]" in text and remote_stderr in text and remote_stderr in logged["output"]
            and (tmp / "mcp.executor").read_text() == "executor\n"
            and counts() == tuple(n + 1 for n in before),
            "MCP read-only command did not traverse both synthetic responders")
    print("PASS: production MCP executor traversed both responders, kept remote stderr, and omitted the sentinel",
          flush=True)


def mcp_connection_failures():
    def reject(config, old, new, diagnostic, increments):
        original = config.read_text()
        before = counts()
        require(old in original, "fixture did not find the option to replace")
        config.write_text(original.replace(old, new))
        try:
            result = mcp_request(read_command)
            text = result["content"][0]["text"]
            require(result["isError"] is True and diagnostic in text and "[exit code: 255]" in text
                    and proof not in text and (tmp / "mcp.executor").read_text() == "executor\n"
                    and counts() == tuple(n + step for n, step in zip(before, increments)),
                    "production executor lost the expected SSH failure or opened an unexpected hop")
            return text
        finally:
            config.write_text(original)

    outer = tmp / "outer-config"
    reject(outer, "known-none", "known-target", "Host key verification failed", (1, 1, 1))
    reject(tmp / "nested-config", "known-none", "known-jump", "Host key verification failed", (1, 1, 0))
    print("PASS: production MCP executor rejects both host-key mismatches and preserves proxy stderr", flush=True)

    refused = reject(outer, "/target-client", "/jump-client", "Permission denied (publickey)", (1, 1, 1))
    before = counts()
    retry = mcp_request(read_command)
    require("повторные вызовы ничего не изменят" in refused
            and retry["isError"] is True and "[exit code: -1]" in retry["content"][0]["text"]
            and (tmp / "login-gate.json").is_file() and not (tmp / "mcp.executor").exists() and counts() == before,
            "production MCP executor lost the SSH authentication error or the login gate did not stop a retry")
    print("PASS: production MCP executor keeps authentication errors and the login gate stops retries", flush=True)


def runtime(mcp_ready, terminal_only):
    try:
        (tmp / "blocked-probe").read_text()
    except PermissionError:
        pass
    else:
        print("NOT RUN: sandbox did not enforce fixture file isolation", file=sys.stderr)
        return skip
    generate_keys()
    with subprocess.Popen([tmp / "proxy-responder"], stdout=subprocess.PIPE, text=True) as responder:
        try:
            require(select.select([responder.stdout], [], [], 5)[0], "fixture responder startup timed out")
            ports = responder.stdout.readline().split()
            require(len(ports) == 2 and all(port.isdecimal() for port in ports), "fixture responder failed to start")
            jump, target = map(int, ports)
            configure(jump, target, mcp_ready)
            check_effective_config(jump, target)
            terminal_checks(jump)
            if mcp_ready:
                mcp_denials()
                mcp_allowed(target)
                mcp_connection_failures()
                return 0
            return 0 if terminal_only else skip
        finally:
            responder.terminate()


def main():
    if sys.argv[1] == "--runtime":
        return runtime(sys.argv[2] == "True", sys.argv[3] == "--terminal-only")
    root, swift_core, developer, swift, go, gofmt, cache, inherited_home, mode = sys.argv[1:]
    paths = {os.path.normpath(path) for path in (pwd.getpwuid(os.getuid()).pw_dir, inherited_home) if path}
    (tmp / "blocked-probe").write_text("sandbox probe\n")
    profile = make_profile("run.sb", paths, loopback=True)
    preflight = run([sandbox, "-f", profile, "/usr/bin/true"])
    if preflight.returncode:
        print("NOT RUN: cannot apply macOS sandbox profile", file=sys.stderr)
        return skip
    builder = make_profile("build.sb", paths)
    if not build_responder(Path(go), Path(gofmt), Path(cache), builder):
        print("NOT RUN: offline Go responder build unavailable", file=sys.stderr)
        return skip
    mcp_ready = False
    if mode == "--terminal-only":
        print("NOT RUN: MCP explicitly disabled by --terminal-only", flush=True)
    else:
        try:
            mcp_ready = build_helper(Path(root), Path(swift_core), Path(developer), Path(swift), builder)
        except subprocess.TimeoutExpired:
            print("NOT RUN: MCP helper compilation timed out", file=sys.stderr)
    runner = tmp / "fixture.py"
    return subprocess.call([sandbox, "-f", profile, sys.executable, "-I", "-S", runner,
                            "--runtime", str(mcp_ready), mode])


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (RuntimeError, OSError, subprocess.TimeoutExpired) as error:
        sys.exit(f"FAIL: {error}")
PY
/usr/bin/env -i HOME="$tmp/home" ZDOTDIR="$tmp/home" TMPDIR="$tmp" \
    PATH=/usr/bin:/bin:/usr/sbin:/sbin LC_ALL=C \
    "$python" -I -S fixture.py "$root" "$swift_core" "$developer" "$swift" "$go" "$gofmt" "$cache" "${HOME-}" "${1-}"
